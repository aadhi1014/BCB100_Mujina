use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::net::TcpListener;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use gpio_cdev::{Chip, LineRequestFlags};
use serde::{Deserialize, Serialize};

// ─────────────────────────────────────────────────────────────────────────────
// Config types (hardware.toml)
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Deserialize, Clone)]
struct HardwareConfig {
    #[serde(default)]
    system: SystemConfig,
    #[serde(rename = "hashboard")]
    hashboards: Vec<HashboardConfig>,
}

#[derive(Debug, Deserialize, Clone)]
struct SystemConfig {
    #[serde(default = "default_poll_ms")]
    detect_poll_ms: u64,
    #[serde(default = "default_debounce")]
    detect_debounce_count: u32,
    #[serde(default = "default_reset_ms")]
    reset_pulse_ms: u64,
}

fn default_poll_ms()   -> u64 { 500 }
fn default_debounce()  -> u32 { 4 }
fn default_reset_ms()  -> u64 { 200 }

impl Default for SystemConfig {
    fn default() -> Self {
        Self {
            detect_poll_ms: default_poll_ms(),
            detect_debounce_count: default_debounce(),
            reset_pulse_ms: default_reset_ms(),
        }
    }
}

#[derive(Debug, Deserialize, Clone)]
struct HashboardConfig {
    slot: u32,
    #[serde(default)]
    name: String,
    #[serde(default = "default_true")]
    enabled: bool,
    serial_port: String,
    #[serde(default = "default_baud")]
    serial_baud: u32,
    detect_chip: String,
    detect_line: u32,
    #[serde(default)]
    detect_active_low: bool,
    reset_chip: String,
    reset_line: u32,
    #[serde(default = "default_true")]
    reset_active_low: bool,
}

fn default_true() -> bool { true }
fn default_baud() -> u32  { 115200 }

// ─────────────────────────────────────────────────────────────────────────────
// Runtime state
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize)]
struct SlotStatus {
    slot:        u32,
    name:        String,
    present:     bool,
    serial_port: String,
    serial_ok:   bool,
    baud:        u32,
    detect_gpio: String,
    reset_gpio:  String,
    last_change: f64,   // unix timestamp
    reset_count: u32,
}

#[derive(Debug)]
struct SlotState {
    cfg:           HashboardConfig,
    present:       bool,
    debounce_count: u32,
    last_change:   f64,
    reset_count:   u32,
}

impl SlotState {
    fn new(cfg: HashboardConfig) -> Self {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64();
        SlotState {
            cfg,
            present: false,
            debounce_count: 0,
            last_change: now,
            reset_count: 0,
        }
    }

    fn to_status(&self) -> SlotStatus {
        let cfg = &self.cfg;
        let serial_ok = Path::new(&cfg.serial_port).exists();
        SlotStatus {
            slot:        cfg.slot,
            name:        cfg.name.clone(),
            present:     self.present,
            serial_port: cfg.serial_port.clone(),
            serial_ok,
            baud:        cfg.serial_baud,
            detect_gpio: format!("{}/line{}", cfg.detect_chip, cfg.detect_line),
            reset_gpio:  format!("{}/line{}", cfg.reset_chip,  cfg.reset_line),
            last_change: self.last_change,
            reset_count: self.reset_count,
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// GPIO helpers — gpio-cdev 0.6 API
// line.request(flags, default_val, consumer) -> LineHandle
// ─────────────────────────────────────────────────────────────────────────────

fn read_gpio(chip_name: &str, line_num: u32, active_low: bool) -> Option<bool> {
    let dev = format!("/dev/{}", chip_name);
    let mut chip = Chip::new(&dev).ok()?;
    let line = chip.get_line(line_num).ok()?;

    let mut flags = LineRequestFlags::INPUT;
    if active_low { flags |= LineRequestFlags::ACTIVE_LOW; }

    let handle = line.request(flags, 0, "hb-manager").ok()?;
    let val = handle.get_value().ok()?;
    Some(val != 0)
}

fn pulse_gpio(chip_name: &str, line_num: u32, active_low: bool, pulse_ms: u64) -> bool {
    let dev = format!("/dev/{}", chip_name);
    let mut chip = match Chip::new(&dev) {
        Ok(c) => c,
        Err(e) => { eprintln!("[hb-manager] GPIO chip {} error: {}", chip_name, e); return false; }
    };
    let line = match chip.get_line(line_num) {
        Ok(l) => l,
        Err(e) => { eprintln!("[hb-manager] GPIO line {} error: {}", line_num, e); return false; }
    };

    // Output, start deasserted (1 when active_low, 0 when active_high)
    let mut flags = LineRequestFlags::OUTPUT;
    if active_low { flags |= LineRequestFlags::ACTIVE_LOW; }
    let init = if active_low { 1u8 } else { 0u8 };

    let handle = match line.request(flags, init, "hb-manager") {
        Ok(h) => h,
        Err(e) => { eprintln!("[hb-manager] GPIO request {}/{} error: {}", chip_name, line_num, e); return false; }
    };

    let _ = handle.set_value(1); // assert (logical 1 → respects active_low flag)
    thread::sleep(Duration::from_millis(pulse_ms));
    let _ = handle.set_value(0); // deassert
    true
}

// Fallback: check if serial port device exists (no GPIO access in QEMU)
fn detect_fallback(cfg: &HashboardConfig) -> bool {
    Path::new(&cfg.serial_port).exists()
}

// ─────────────────────────────────────────────────────────────────────────────
// Manager
// ─────────────────────────────────────────────────────────────────────────────

type SharedStates = Arc<Mutex<HashMap<u32, SlotState>>>;

fn load_config(path: &str) -> HardwareConfig {
    match fs::read_to_string(path) {
        Ok(s) => toml::from_str(&s).unwrap_or_else(|e| {
            eprintln!("[hb-manager] Config parse error: {} — using defaults", e);
            default_config()
        }),
        Err(_) => {
            eprintln!("[hb-manager] Config not found at {} — using defaults", path);
            default_config()
        }
    }
}

fn default_config() -> HardwareConfig {
    // Mirrors hardware.toml for BCB100 (ii1-am2), GPIO from stm32mp157c-ii1-am2.dts
    HardwareConfig {
        system: SystemConfig::default(),
        hashboards: vec![
            HashboardConfig { slot: 0, name: "HB0".into(), enabled: true,
                serial_port: "/dev/hb0".into(), serial_baud: 115200,
                detect_chip: "gpiochip3".into(), detect_line: 4,  detect_active_low: false,
                reset_chip:  "gpiochip3".into(), reset_line:  10, reset_active_low: true },
            HashboardConfig { slot: 1, name: "HB1".into(), enabled: true,
                serial_port: "/dev/hb1".into(), serial_baud: 115200,
                detect_chip: "gpiochip6".into(), detect_line: 10, detect_active_low: false,
                reset_chip:  "gpiochip5".into(), reset_line:  9,  reset_active_low: true },
            HashboardConfig { slot: 2, name: "HB2".into(), enabled: true,
                serial_port: "/dev/hb2".into(), serial_baud: 115200,
                detect_chip: "gpiochip4".into(), detect_line: 10, detect_active_low: false,
                reset_chip:  "gpiochip5".into(), reset_line:  8,  reset_active_low: true },
            HashboardConfig { slot: 3, name: "HB3".into(), enabled: true,
                serial_port: "/dev/hb3".into(), serial_baud: 115200,
                detect_chip: "gpiochip4".into(), detect_line: 13, detect_active_low: false,
                reset_chip:  "gpiochip4".into(), reset_line:  11, reset_active_low: true },
        ],
    }
}

fn poll_once(states: &SharedStates, cfg: &HardwareConfig) {
    let debounce = cfg.system.detect_debounce_count;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64();

    let mut map = states.lock().unwrap();
    for hb in &cfg.hashboards {
        if !hb.enabled { continue; }
        let slot = map.get_mut(&hb.slot).unwrap();

        // Try GPIO; fall back to serial-port existence check
        let raw_present = read_gpio(&hb.detect_chip, hb.detect_line, hb.detect_active_low)
            .unwrap_or_else(|| detect_fallback(hb));

        if raw_present {
            slot.debounce_count = (slot.debounce_count + 1).min(debounce + 1);
        } else {
            slot.debounce_count = slot.debounce_count.saturating_sub(1);
        }

        let was_present = slot.present;
        let now_present = slot.debounce_count >= debounce;

        if now_present != was_present {
            slot.present = now_present;
            slot.last_change = now;
            let event = if now_present { "inserted" } else { "removed" };
            eprintln!("[hb-manager] Slot {} ({}): hashboard {}", hb.slot, hb.name, event);

            // Fire-and-forget notification to Mujina
            let port_str = hb.serial_port.clone();
            let slot_n   = hb.slot;
            let name     = hb.name.clone();
            let mujina   = std::env::var("MUJINA_API")
                .unwrap_or_else(|_| "http://localhost:4028".into());
            thread::spawn(move || {
                notify_mujina(&mujina, slot_n, &name, now_present, &port_str);
            });
        }
    }
}

fn notify_mujina(base_url: &str, slot: u32, name: &str, present: bool, port: &str) {
    use std::net::TcpStream;
    let event = if present { "board_inserted" } else { "board_removed" };
    let body = format!(
        r#"{{"event":"{}","slot":{},"name":"{}","serial_port":"{}"}}"#,
        event, slot, name, port
    );
    let url = format!("{}/api/v1/events", base_url);
    // Minimal HTTP POST without pulling in reqwest
    let host = url.trim_start_matches("http://");
    let (host, path) = if let Some(idx) = host.find('/') {
        (&host[..idx], &host[idx..])
    } else {
        (host, "/api/v1/events")
    };
    if let Ok(mut stream) = TcpStream::connect(host) {
        let req = format!(
            "POST {} HTTP/1.0\r\nHost: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            path, host, body.len(), body
        );
        let _ = stream.write_all(req.as_bytes());
    }
}

fn reset_slot(states: &SharedStates, cfg: &HardwareConfig, slot: u32) -> serde_json::Value {
    let hb = match cfg.hashboards.iter().find(|h| h.slot == slot) {
        Some(h) => h,
        None => return serde_json::json!({ "error": format!("Unknown slot {}", slot) }),
    };
    let pulse_ms = cfg.system.reset_pulse_ms;
    let ok = pulse_gpio(&hb.reset_chip, hb.reset_line, hb.reset_active_low, pulse_ms);
    {
        let mut map = states.lock().unwrap();
        if let Some(s) = map.get_mut(&slot) {
            s.reset_count += 1;
        }
    }
    serde_json::json!({
        "ok": ok,
        "slot": slot,
        "name": hb.name,
        "pulse_ms": pulse_ms,
    })
}

// ─────────────────────────────────────────────────────────────────────────────
// HTTP API  (GET /status  GET /status/<N>  GET /present  POST /reset/<N>)
// ─────────────────────────────────────────────────────────────────────────────

fn json_response(code: u16, body: &str) -> String {
    let reason = match code { 200 => "OK", 404 => "Not Found", _ => "Error" };
    format!(
        "HTTP/1.0 {} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
        code, reason, body.len(), body
    )
}

fn serve(states: SharedStates, cfg: Arc<HardwareConfig>, port: u16) {
    let listener = TcpListener::bind(format!("0.0.0.0:{}", port))
        .expect("Failed to bind API port");
    eprintln!("[hb-manager] API listening on 0.0.0.0:{}", port);

    for stream in listener.incoming() {
        let mut stream = match stream { Ok(s) => s, Err(_) => continue };
        let states = Arc::clone(&states);
        let cfg    = Arc::clone(&cfg);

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

            // Read remaining headers (discard)
            loop {
                let mut line = String::new();
                let _ = reader.read_line(&mut line);
                if line == "\r\n" || line.is_empty() { break; }
            }

            let response = match (method, segs.as_slice()) {
                ("GET", ["health"]) => {
                    let map = states.lock().unwrap();
                    let present = map.values().filter(|s| s.present).count();
                    json_response(200, &serde_json::json!({
                        "ok": true,
                        "slots": map.len(),
                        "present": present,
                    }).to_string())
                }
                ("GET", ["status"]) => {
                    let map = states.lock().unwrap();
                    let all: Vec<_> = map.values().map(|s| s.to_status()).collect();
                    json_response(200, &serde_json::to_string(&all).unwrap())
                }
                ("GET", ["status", n]) => {
                    if let Ok(slot) = n.parse::<u32>() {
                        let map = states.lock().unwrap();
                        match map.get(&slot) {
                            Some(s) => json_response(200, &serde_json::to_string(&s.to_status()).unwrap()),
                            None    => json_response(404, &serde_json::json!({"error": "Unknown slot"}).to_string()),
                        }
                    } else {
                        json_response(404, r#"{"error":"Invalid slot"}"#)
                    }
                }
                ("GET", ["present"]) => {
                    let map = states.lock().unwrap();
                    let present: Vec<_> = map.values()
                        .filter(|s| s.present)
                        .map(|s| s.to_status())
                        .collect();
                    json_response(200, &serde_json::to_string(&present).unwrap())
                }
                ("POST", ["reset", "all"]) => {
                    let slots: Vec<u32> = {
                        let map = states.lock().unwrap();
                        map.values().filter(|s| s.present).map(|s| s.cfg.slot).collect()
                    };
                    let results: Vec<_> = slots.iter()
                        .map(|&s| reset_slot(&states, &cfg, s))
                        .collect();
                    json_response(200, &serde_json::to_string(&results).unwrap())
                }
                ("POST", ["reset", n]) => {
                    if let Ok(slot) = n.parse::<u32>() {
                        let result = reset_slot(&states, &cfg, slot);
                        json_response(200, &result.to_string())
                    } else {
                        json_response(404, r#"{"error":"Invalid slot"}"#)
                    }
                }
                _ => json_response(404, r#"{"error":"Not found"}"#),
            };

            let _ = stream.write_all(response.as_bytes());
        });
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Main
// ─────────────────────────────────────────────────────────────────────────────

fn main() {
    let args: Vec<String> = std::env::args().collect();

    let mut config_path = "/etc/mujina/hardware.toml".to_string();
    let mut api_port: u16 = 8082;
    let mut one_shot_detect = false;
    let mut reset_target: Option<String> = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--config" | "-c"  => { i += 1; config_path = args[i].clone(); }
            "--port"   | "-p"  => { i += 1; api_port = args[i].parse().expect("Invalid port"); }
            "--detect"          => { one_shot_detect = true; }
            "--reset"           => { i += 1; reset_target = Some(args[i].clone()); }
            "--help"   | "-h"  => {
                println!("Usage: hb-manager [--config PATH] [--port N] [--detect] [--reset SLOT|all]");
                println!("  Daemon mode (default): poll GPIOs + serve REST API on --port (default 8082)");
                println!("  --detect: one-shot print of slot states");
                println!("  --reset SLOT|all: pulse reset GPIO for one or all slots");
                return;
            }
            other => { eprintln!("Unknown arg: {}", other); std::process::exit(1); }
        }
        i += 1;
    }

    let cfg = load_config(&config_path);

    // Build initial state map
    let mut map: HashMap<u32, SlotState> = HashMap::new();
    for hb in &cfg.hashboards {
        if hb.enabled {
            let mut slot_cfg = hb.clone();
            if slot_cfg.name.is_empty() {
                slot_cfg.name = format!("HB{}", hb.slot);
            }
            map.insert(hb.slot, SlotState::new(slot_cfg));
        }
    }

    let states: SharedStates = Arc::new(Mutex::new(map));
    let cfg = Arc::new(cfg);

    // ── One-shot detect ──────────────────────────────────────────────────────
    if one_shot_detect {
        poll_once(&states, &cfg);
        let map = states.lock().unwrap();
        println!("{:<6} {:<6} {:<10} {:<16} {}", "Slot", "Name", "Present", "Serial", "Serial OK");
        println!("{}", "─".repeat(55));
        for s in map.values() {
            let st = s.to_status();
            println!("{:<6} {:<6} {:<10} {:<16} {}",
                st.slot,
                st.name,
                if st.present { "YES" } else { "no" },
                st.serial_port,
                if st.serial_ok { "OK" } else { "missing" },
            );
        }
        return;
    }

    // ── One-shot reset ───────────────────────────────────────────────────────
    if let Some(target) = reset_target {
        if target == "all" {
            let slots: Vec<u32> = cfg.hashboards.iter().map(|h| h.slot).collect();
            for slot in slots {
                let result = reset_slot(&states, &cfg, slot);
                println!("{}", result);
            }
        } else {
            let slot: u32 = target.parse().expect("SLOT must be a number or 'all'");
            let result = reset_slot(&states, &cfg, slot);
            println!("{}", result);
        }
        return;
    }

    // ── Daemon mode ──────────────────────────────────────────────────────────
    let poll_ms = cfg.system.detect_poll_ms;
    let poll_states = Arc::clone(&states);
    let poll_cfg    = Arc::clone(&cfg);
    thread::spawn(move || {
        eprintln!("[hb-manager] Poll loop started ({} slots, {}ms interval)",
            poll_cfg.hashboards.len(), poll_ms);
        loop {
            poll_once(&poll_states, &poll_cfg);
            thread::sleep(Duration::from_millis(poll_ms));
        }
    });

    serve(states, cfg, api_port);
}
