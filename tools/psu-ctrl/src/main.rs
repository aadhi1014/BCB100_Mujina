/// Bitmain APW-series PSU controller for BCB100
///
/// Protocol: proprietary Bitmain I2C (NOT PMBus), reverse-engineered from
/// BitmainPSU_i2c_Handshake.xlsx captured from live S19/BOS I2C traffic.
///
/// Packet format (write):
///   [0x55] [0xAA] [LEN] [CMD] [PARAM_L?] [PARAM_H?] [CKSUM_L] [CKSUM_H]
///
/// Packet format (response):
///   [0x55] [0xAA] [LEN] [CMD_ECHO] [DATA...] [CKSUM_L] [CKSUM_H]
///
/// Voltage LUT: 256-entry table maps u8 index → ADC count.
/// V = 0.015890 × ADC − 0.03215
///
/// REST API (port 8081):
///   GET  /status              → voltage, model, fw version, watchdog
///   GET  /health              → {"ok": true}
///   POST /voltage/<v_x100>    → set voltage (e.g. /voltage/1250 = 12.50V)
///   POST /watchdog/pet        → pet watchdog
///   POST /watchdog/disable    → disable watchdog

use i2cdev::core::I2CDevice;
use i2cdev::linux::LinuxI2CDevice;
use serde::Serialize;
use std::io::Write;
use std::net::TcpListener;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

// ─────────────────────────────────────────────────────────────────────────────
// Voltage LUT (256 entries: index → ADC count)
// Source: BitmainPSU_i2c_Handshake.xlsx, "LUT" sheet.
// ─────────────────────────────────────────────────────────────────────────────
#[rustfmt::skip]
const VOLTAGE_LUT: [u16; 256] = [
    // 0x00-0x0F
    957, 956, 955, 955, 954, 953, 952, 951, 951, 950, 949, 948, 947, 947, 946, 945,
    // 0x10-0x1F
    944, 944, 943, 942, 941, 940, 940, 939, 938, 937, 936, 936, 935, 934, 933, 932,
    // 0x20-0x2F
    932, 931, 930, 929, 928, 928, 927, 926, 925, 924, 924, 923, 922, 921, 920, 920,
    // 0x30-0x3F
    919, 918, 917, 917, 916, 915, 914, 913, 913, 912, 911, 910, 909, 909, 908, 907,
    // 0x40-0x4F
    906, 905, 905, 904, 903, 902, 901, 901, 900, 899, 898, 897, 897, 896, 895, 894,
    // 0x50-0x5F
    893, 893, 892, 891, 890, 890, 889, 888, 887, 886, 886, 885, 884, 883, 882, 882,
    // 0x60-0x6F
    881, 880, 879, 878, 878, 877, 876, 875, 874, 874, 873, 872, 871, 870, 870, 869,
    // 0x70-0x7F
    868, 867, 866, 866, 865, 864, 863, 863, 862, 861, 860, 859, 859, 858, 857, 856,
    // 0x80-0x8F
    855, 855, 854, 853, 852, 851, 851, 850, 849, 848, 847, 847, 846, 845, 844, 843,
    // 0x90-0x9F
    843, 842, 841, 840, 839, 839, 838, 837, 836, 836, 835, 834, 833, 832, 832, 831,
    // 0xA0-0xAF
    830, 829, 828, 828, 827, 826, 825, 824, 824, 823, 822, 821, 820, 820, 819, 818,
    // 0xB0-0xBF
    817, 816, 816, 815, 814, 813, 812, 812, 811, 810, 809, 809, 808, 807, 806, 805,
    // 0xC0-0xCF
    805, 804, 803, 802, 801, 801, 800, 799, 798, 797, 797, 796, 795, 794, 793, 793,
    // 0xD0-0xDF
    792, 791, 790, 789, 789, 788, 787, 786, 785, 785, 784, 783, 782, 782, 781, 780,
    // 0xE0-0xEF
    779, 778, 778, 777, 776, 775, 774, 774, 773, 772, 771, 770, 770, 769, 768, 767,
    // 0xF0-0xFF
    766, 766, 765, 764, 763, 762, 762, 761, 760, 759, 759, 758, 757, 756, 755, 755,
];

// ADC → Voltage calibration:  V = SLOPE × adc + INTERCEPT
const V_SLOPE:     f64 = 0.015890;
const V_INTERCEPT: f64 = -0.03215;

fn adc_to_volts(adc: u16) -> f64 {
    V_SLOPE * adc as f64 + V_INTERCEPT
}

/// Find the LUT index whose ADC value is closest to the requested voltage.
fn volts_to_lut_index(target_v: f64) -> u8 {
    let target_adc = (target_v - V_INTERCEPT) / V_SLOPE;
    VOLTAGE_LUT
        .iter()
        .enumerate()
        .min_by_key(|(_, &adc)| ((adc as f64 - target_adc).abs() * 1000.0) as u64)
        .map(|(idx, _)| idx as u8)
        .unwrap_or(0xF0) // default ~12.15V
}

fn hw_version_name(hw_byte: u8) -> &'static str {
    match hw_byte {
        0x42 | 0x43 => "APW9+",
        0x62        => "APW111721a",
        0x64        => "APW111721b",
        0x71        => "APW121215a",
        0x72        => "APW121215b",
        0x73        => "APW121417a",
        0x74        => "APW121215c",
        0x75        => "APW121215e",
        0x76        => "APW121215f",
        0x77        => "APW121215d",
        0x78        => "APW121417b",
        0xC1        => "APW171215a (S21)",
        0xC2        => "APW??? (S21)",
        _           => "Unknown",
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Packet builder / parser
// ─────────────────────────────────────────────────────────────────────────────

const PREAMBLE: [u8; 2] = [0x55, 0xAA];

const CMD_GET_FW_VER:      u8 = 0x01;
const CMD_GET_HW_VER:      u8 = 0x02;
const CMD_GET_VOLT_SETTING: u8 = 0x03;
const CMD_MEASURE_VOLT:    u8 = 0x04;
const CMD_PET_WATCHDOG:    u8 = 0x0A;
const CMD_DISABLE_WDT:     u8 = 0x81;
const CMD_SET_VOLTAGE:     u8 = 0x83;

fn checksum16(payload: &[u8]) -> [u8; 2] {
    let sum: u16 = payload.iter().fold(0u16, |a, &b| a.wrapping_add(b as u16));
    [sum as u8, (sum >> 8) as u8] // little-endian
}

fn build_packet(cmd: u8, param: Option<u16>) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(10);
    pkt.extend_from_slice(&PREAMBLE);

    let payload: Vec<u8> = match param {
        None => {
            let p = vec![0x04u8, cmd];
            let ck = checksum16(&p);
            [p.as_slice(), &ck].concat()
        }
        Some(v) => {
            let p = vec![0x06u8, cmd, (v & 0xFF) as u8, (v >> 8) as u8];
            let ck = checksum16(&p);
            [p.as_slice(), &ck].concat()
        }
    };
    pkt.extend_from_slice(&payload);
    pkt
}

#[derive(Debug)]
struct ParsedResponse {
    valid:      bool,
    cmd_echo:   u8,
    data:       Vec<u8>,
}

fn parse_response(raw: &[u8]) -> ParsedResponse {
    let invalid = ParsedResponse { valid: false, cmd_echo: 0, data: vec![] };

    if raw.len() < 6 { return invalid; }
    if raw[0] != 0x55 || raw[1] != 0xAA { return invalid; }

    let length = raw[2] as usize;
    if raw.len() < 2 + length { return invalid; }

    let payload_no_ck = &raw[2..2 + length - 2];
    let ck_l = raw[2 + length - 2];
    let ck_h = raw[2 + length - 1];
    let recv_ck = (ck_l as u16) | ((ck_h as u16) << 8);
    let exp_ck: u16 = payload_no_ck.iter().fold(0u16, |a, &b| a.wrapping_add(b as u16));

    ParsedResponse {
        valid:    recv_ck == exp_ck,
        cmd_echo: raw[3],
        data:     raw[4..2 + length - 2].to_vec(),
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// PSU driver
// ─────────────────────────────────────────────────────────────────────────────

struct Psu {
    dev:          LinuxI2CDevice,
    read_len:     usize,
    inter_cmd_ms: u64,
}

impl Psu {
    fn open(bus: u8, addr: u16) -> Result<Self, String> {
        let path = format!("/dev/i2c-{}", bus);
        let dev = LinuxI2CDevice::new(&path, addr)
            .map_err(|e| format!("I2C open failed {}: {}", path, e))?;
        Ok(Psu { dev, read_len: 9, inter_cmd_ms: 20 })
    }

    fn cmd(&mut self, cmd: u8, param: Option<u16>) -> Result<ParsedResponse, String> {
        let pkt = build_packet(cmd, param);
        self.dev.write(&pkt)
            .map_err(|e| format!("I2C write error: {}", e))?;
        thread::sleep(Duration::from_millis(self.inter_cmd_ms));
        let mut buf = vec![0u8; self.read_len];
        self.dev.read(&mut buf)
            .map_err(|e| format!("I2C read error: {}", e))?;
        let resp = parse_response(&buf);
        if !resp.valid {
            return Err(format!("Bad checksum for cmd 0x{:02X}", cmd));
        }
        Ok(resp)
    }

    fn fw_version(&mut self) -> Result<String, String> {
        let r = self.cmd(CMD_GET_FW_VER, None)?;
        if r.data.len() >= 2 {
            Ok(format!("{}.{}", r.data[0], r.data[1]))
        } else {
            Ok(format!("{:?}", r.data))
        }
    }

    fn hw_version(&mut self) -> Result<(u8, &'static str), String> {
        let r = self.cmd(CMD_GET_HW_VER, None)?;
        let byte = *r.data.first().unwrap_or(&0);
        Ok((byte, hw_version_name(byte)))
    }

    fn get_voltage_setting(&mut self) -> Result<(u8, f64), String> {
        let r = self.cmd(CMD_GET_VOLT_SETTING, None)?;
        let idx = *r.data.first().unwrap_or(&0xF0);
        let adc = VOLTAGE_LUT[idx as usize];
        Ok((idx, adc_to_volts(adc)))
    }

    fn measure_voltage(&mut self) -> Result<f64, String> {
        let r = self.cmd(CMD_MEASURE_VOLT, None)?;
        if r.data.len() >= 2 {
            let adc = (r.data[0] as u16) | ((r.data[1] as u16) << 8);
            Ok(adc_to_volts(adc))
        } else if !r.data.is_empty() {
            Ok(adc_to_volts(r.data[0] as u16))
        } else {
            Err("Empty voltage response".into())
        }
    }

    fn set_voltage(&mut self, target_v: f64) -> Result<(u8, f64), String> {
        let idx = volts_to_lut_index(target_v);
        self.cmd(CMD_SET_VOLTAGE, Some(idx as u16))?;
        let achieved_adc = VOLTAGE_LUT[idx as usize];
        Ok((idx, adc_to_volts(achieved_adc)))
    }

    fn pet_watchdog(&mut self) -> Result<(), String> {
        self.cmd(CMD_PET_WATCHDOG, None)?;
        Ok(())
    }

    fn disable_watchdog(&mut self) -> Result<(), String> {
        self.cmd(CMD_DISABLE_WDT, None)?;
        Ok(())
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Shared status
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Default)]
struct PsuStatus {
    model:           String,
    fw_version:      String,
    voltage_setting: f64,
    lut_index:       u8,
    voltage_measured: f64,
    healthy:         bool,
    last_error:      Option<String>,
}

type SharedPsu    = Arc<Mutex<Psu>>;
type SharedStatus = Arc<Mutex<PsuStatus>>;

// ─────────────────────────────────────────────────────────────────────────────
// HTTP API
// ─────────────────────────────────────────────────────────────────────────────

fn json_response(code: u16, body: &str) -> String {
    let reason = match code { 200 => "OK", 404 => "Not Found", _ => "Error" };
    format!(
        "HTTP/1.0 {} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
        code, reason, body.len(), body
    )
}

fn serve(psu: SharedPsu, status: SharedStatus, port: u16) {
    let listener = TcpListener::bind(format!("0.0.0.0:{}", port))
        .expect("Failed to bind PSU API port");
    eprintln!("[psu-ctrl] API listening on 0.0.0.0:{}", port);

    for stream in listener.incoming() {
        let mut stream = match stream { Ok(s) => s, Err(_) => continue };
        let psu    = Arc::clone(&psu);
        let status = Arc::clone(&status);

        thread::spawn(move || {
            use std::io::BufRead;
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut req_line = String::new();
            let _ = reader.read_line(&mut req_line);

            let parts: Vec<&str> = req_line.split_whitespace().collect();
            if parts.len() < 2 { return; }
            let method = parts[0];
            let path   = parts[1].trim_end_matches('/');
            let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();

            loop {
                let mut line = String::new();
                let _ = reader.read_line(&mut line);
                if line == "\r\n" || line.is_empty() { break; }
            }

            let response = match (method, segs.as_slice()) {
                ("GET", ["health"]) => {
                    let st = status.lock().unwrap();
                    json_response(200, &serde_json::json!({
                        "ok": st.healthy,
                        "model": st.model,
                    }).to_string())
                }
                ("GET", ["status"]) => {
                    let st = status.lock().unwrap().clone();
                    json_response(200, &serde_json::to_string(&st).unwrap())
                }
                ("POST", ["voltage", v_str]) => {
                    // v_str is voltage × 100 (integer), e.g. "1250" = 12.50V
                    match v_str.parse::<u32>() {
                        Ok(v_x100) => {
                            let target_v = v_x100 as f64 / 100.0;
                            let result = psu.lock().unwrap().set_voltage(target_v);
                            match result {
                                Ok((idx, achieved)) => {
                                    let mut st = status.lock().unwrap();
                                    st.voltage_setting = achieved;
                                    st.lut_index = idx;
                                    json_response(200, &serde_json::json!({
                                        "ok": true,
                                        "requested_v": target_v,
                                        "achieved_v": achieved,
                                        "lut_index": idx,
                                    }).to_string())
                                }
                                Err(e) => json_response(500, &serde_json::json!({"error": e}).to_string()),
                            }
                        }
                        Err(_) => json_response(400, r#"{"error":"voltage must be integer (V×100)"}"#),
                    }
                }
                ("POST", ["watchdog", "pet"]) => {
                    match psu.lock().unwrap().pet_watchdog() {
                        Ok(())  => json_response(200, r#"{"ok":true}"#),
                        Err(e)  => json_response(500, &serde_json::json!({"error": e}).to_string()),
                    }
                }
                ("POST", ["watchdog", "disable"]) => {
                    match psu.lock().unwrap().disable_watchdog() {
                        Ok(())  => json_response(200, r#"{"ok":true}"#),
                        Err(e)  => json_response(500, &serde_json::json!({"error": e}).to_string()),
                    }
                }
                _ => json_response(404, r#"{"error":"Not found"}"#),
            };

            let _ = stream.write_all(response.as_bytes());
        });
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Background watchdog pet loop
// ─────────────────────────────────────────────────────────────────────────────

fn watchdog_loop(psu: SharedPsu, status: SharedStatus, interval_s: u64) {
    thread::spawn(move || {
        loop {
            thread::sleep(Duration::from_secs(interval_s));
            let result = psu.lock().unwrap().pet_watchdog();
            let mut st = status.lock().unwrap();
            match result {
                Ok(()) => {
                    st.healthy    = true;
                    st.last_error = None;
                }
                Err(e) => {
                    eprintln!("[psu-ctrl] Watchdog pet failed: {}", e);
                    st.healthy    = false;
                    st.last_error = Some(e);
                }
            }
        }
    });
}

// Background voltage monitor (refresh status every 10s)
fn monitor_loop(psu: SharedPsu, status: SharedStatus) {
    thread::spawn(move || {
        loop {
            thread::sleep(Duration::from_secs(10));
            let mut psu = psu.lock().unwrap();
            let measured = psu.measure_voltage().unwrap_or(0.0);
            let setting  = psu.get_voltage_setting().unwrap_or((0xF0, 0.0));
            drop(psu);
            let mut st = status.lock().unwrap();
            st.voltage_measured = measured;
            st.voltage_setting  = setting.1;
            st.lut_index        = setting.0;
        }
    });
}

// ─────────────────────────────────────────────────────────────────────────────
// Main
// ─────────────────────────────────────────────────────────────────────────────

fn main() {
    let args: Vec<String> = std::env::args().collect();

    let mut bus:    u8  = 1;
    let mut addr:   u16 = 0x26;
    let mut port:   u16 = 8081;
    let mut action: Option<String> = None;
    let mut value:  Option<f64>    = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--bus"   | "-b" => { i += 1; bus  = args[i].parse().expect("bus number"); }
            "--addr"  | "-a" => {
                i += 1;
                let s = args[i].trim_start_matches("0x");
                addr = u16::from_str_radix(s, 16).expect("I2C address");
            }
            "--port"  | "-p" => { i += 1; port  = args[i].parse().expect("port"); }
            "--action"       => { i += 1; action = Some(args[i].clone()); }
            "--value"        => { i += 1; value  = Some(args[i].parse().expect("value")); }
            "--help" | "-h"  => {
                println!("Usage: psu-ctrl [--bus N] [--addr HEX] [--port N] [--action ACT] [--value V]");
                println!("  Actions: status | monitor | set-voltage | pet | disable-wdt | api-server");
                println!("  Daemon:  psu-ctrl  (no --action → api-server + background monitor + watchdog)");
                return;
            }
            other => { eprintln!("Unknown arg: {}", other); std::process::exit(1); }
        }
        i += 1;
    }

    // Open PSU
    let mut psu = match Psu::open(bus, addr) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("[psu-ctrl] {}", e);
            std::process::exit(1);
        }
    };

    match action.as_deref() {
        Some("status") => {
            match (psu.hw_version(), psu.fw_version(), psu.get_voltage_setting(), psu.measure_voltage()) {
                (Ok((hw_byte, model)), Ok(fw), Ok((idx, v_set)), Ok(v_meas)) => {
                    println!("Model:     {} (0x{:02X})", model, hw_byte);
                    println!("FW:        {}", fw);
                    println!("V setting: {:.3} V  (LUT index 0x{:02X})", v_set, idx);
                    println!("V measured:{:.3} V", v_meas);
                }
                _ => eprintln!("Failed to query PSU"),
            }
        }
        Some("set-voltage") => {
            let v = value.expect("--value required for set-voltage");
            match psu.set_voltage(v) {
                Ok((idx, achieved)) =>
                    println!("Voltage set: {:.3} V  (LUT 0x{:02X}, target {:.3} V)", achieved, idx, v),
                Err(e) => eprintln!("Error: {}", e),
            }
        }
        Some("pet") => {
            match psu.pet_watchdog() {
                Ok(())  => println!("Watchdog petted"),
                Err(e)  => eprintln!("Error: {}", e),
            }
        }
        Some("disable-wdt") => {
            match psu.disable_watchdog() {
                Ok(())  => println!("Watchdog disabled"),
                Err(e)  => eprintln!("Error: {}", e),
            }
        }
        // Daemon mode (default, or explicit "api-server")
        None | Some("api-server") | Some("monitor") => {
            // Read initial status
            let init_status = PsuStatus {
                model: psu.hw_version().map(|(_, n)| n.to_string()).unwrap_or_default(),
                fw_version: psu.fw_version().unwrap_or_default(),
                voltage_setting: psu.get_voltage_setting().map(|(_, v)| v).unwrap_or(0.0),
                lut_index: psu.get_voltage_setting().map(|(i, _)| i).unwrap_or(0),
                voltage_measured: psu.measure_voltage().unwrap_or(0.0),
                healthy: true,
                last_error: None,
            };
            eprintln!("[psu-ctrl] Model: {}  FW: {}  V: {:.3}V measured",
                init_status.model, init_status.fw_version, init_status.voltage_measured);

            let psu    = Arc::new(Mutex::new(psu));
            let status = Arc::new(Mutex::new(init_status));

            // Pet watchdog every 30s
            watchdog_loop(Arc::clone(&psu), Arc::clone(&status), 30);
            // Refresh voltage reading every 10s
            monitor_loop(Arc::clone(&psu), Arc::clone(&status));

            serve(psu, status, port);
        }
        Some(other) => {
            eprintln!("Unknown action: {}", other);
            std::process::exit(1);
        }
    }
}
