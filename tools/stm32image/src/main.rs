use std::env;
use std::fs;
use std::io::{self, Write};
use std::process;

const MAGIC: u32 = 0x324D5453; // "STM2" little-endian
const HEADER_SIZE: usize = 256;

/// STM32MP1 .stm32 image header (256 bytes, all little-endian)
///
/// Offset  Size  Field
///      0     4  magic           = 0x324D5453
///      4    64  image_signature (zeros, no signature)
///     68     4  image_checksum  (sum of all payload bytes, truncated to u32)
///     72     4  header_version  = [0x00, 0x00, 0x01, 0x00]
///     76     4  image_length
///     80     4  image_entry_point
///     84     4  reserved1       = 0
///     88     4  load_address
///     92     4  reserved2       = 0
///     96     4  version_number  = 0
///    100     4  option_flags    = 0x00000001 (no signature verification)
///    104     4  ecdsa_algorithm = 1
///    108    64  ecdsa_public_key (zeros)
///    172    80  padding         (zeros)
///    252     4  binary_type     (0 = U-Boot / SSBL, 0x10 = TF-A BL2)
#[repr(C, packed)]
struct Stm32Header {
    magic:           u32,
    image_signature: [u8; 64],
    image_checksum:  u32,
    header_version:  [u8; 4],
    image_length:    u32,
    entry_point:     u32,
    reserved1:       u32,
    load_address:    u32,
    reserved2:       u32,
    version_number:  u32,
    option_flags:    u32,
    ecdsa_algorithm: u32,
    ecdsa_public_key:[u8; 64],
    padding:         [u8; 80],
    binary_type:     u32,
}

impl Stm32Header {
    fn new(payload: &[u8], load_addr: u32, entry_addr: u32, binary_type: u32) -> Self {
        let checksum = payload.iter().fold(0u32, |acc, &b| acc.wrapping_add(b as u32));
        Self {
            magic:            MAGIC,
            image_signature:  [0u8; 64],
            image_checksum:   checksum,
            header_version:   [0x00, 0x00, 0x01, 0x00],
            image_length:     payload.len() as u32,
            entry_point:      entry_addr,
            reserved1:        0,
            load_address:     load_addr,
            reserved2:        0,
            version_number:   0,
            option_flags:     0x00000001, // no signature verification
            ecdsa_algorithm:  1,
            ecdsa_public_key: [0u8; 64],
            padding:          [0u8; 80],
            binary_type,
        }
    }

    fn to_bytes(&self) -> [u8; HEADER_SIZE] {
        let mut buf = [0u8; HEADER_SIZE];
        let mut pos = 0;

        buf[pos..pos+4].copy_from_slice(&self.magic.to_le_bytes()); pos += 4;
        buf[pos..pos+64].copy_from_slice(&self.image_signature);    pos += 64;
        buf[pos..pos+4].copy_from_slice(&self.image_checksum.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.header_version);      pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.image_length.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.entry_point.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.reserved1.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.load_address.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.reserved2.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.version_number.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.option_flags.to_le_bytes()); pos += 4;
        buf[pos..pos+4].copy_from_slice(&self.ecdsa_algorithm.to_le_bytes()); pos += 4;
        buf[pos..pos+64].copy_from_slice(&self.ecdsa_public_key);   pos += 64;
        buf[pos..pos+80].copy_from_slice(&self.padding);            pos += 80;
        buf[pos..pos+4].copy_from_slice(&self.binary_type.to_le_bytes());

        buf
    }
}

fn usage(prog: &str) {
    eprintln!("Usage: {prog} -s <src.bin> -d <dst.stm32> -a <load_addr_hex> [-e <entry_addr_hex>] [-t <binary_type>]");
    eprintln!();
    eprintln!("  -s, --src    Input raw binary");
    eprintln!("  -d, --dst    Output .stm32 image");
    eprintln!("  -a, --addr   Load address (hex, e.g. 0xC0100000)");
    eprintln!("  -e, --entry  Entry point address (hex, defaults to load address)");
    eprintln!("  -t, --type   Binary type: 0=U-Boot/SSBL (default), 0x10=TF-A BL2");
    eprintln!();
    eprintln!("Examples:");
    eprintln!("  # TF-A BL2 (FSBL)");
    eprintln!("  {prog} -s bl2.bin -d tf-a.stm32 -a 0x2FFC2500 -t 0x10");
    eprintln!("  # U-Boot (SSBL)");
    eprintln!("  {prog} -s u-boot.bin -d u-boot.stm32 -a 0xC0100000");
}

fn parse_hex(s: &str) -> Result<u32, String> {
    let s = s.trim_start_matches("0x").trim_start_matches("0X");
    u32::from_str_radix(s, 16).map_err(|e| format!("invalid hex '{}': {}", s, e))
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let prog = &args[0];

    let mut src: Option<String> = None;
    let mut dst: Option<String> = None;
    let mut load_addr: Option<u32> = None;
    let mut entry_addr: Option<u32> = None;
    let mut binary_type: u32 = 0;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "-s" | "--src"   => { i += 1; src = Some(args[i].clone()); }
            "-d" | "--dst"   => { i += 1; dst = Some(args[i].clone()); }
            "-a" | "--addr"  => {
                i += 1;
                match parse_hex(&args[i]) {
                    Ok(v)  => load_addr = Some(v),
                    Err(e) => { eprintln!("Error: {e}"); process::exit(1); }
                }
            }
            "-e" | "--entry" => {
                i += 1;
                match parse_hex(&args[i]) {
                    Ok(v)  => entry_addr = Some(v),
                    Err(e) => { eprintln!("Error: {e}"); process::exit(1); }
                }
            }
            "-t" | "--type"  => {
                i += 1;
                match parse_hex(&args[i]) {
                    Ok(v)  => binary_type = v,
                    Err(e) => { eprintln!("Error: {e}"); process::exit(1); }
                }
            }
            "-h" | "--help"  => { usage(prog); process::exit(0); }
            other => {
                eprintln!("Unknown argument: {other}");
                usage(prog);
                process::exit(1);
            }
        }
        i += 1;
    }

    let src  = src.unwrap_or_else(|| { eprintln!("Error: -s required"); usage(prog); process::exit(1); });
    let dst  = dst.unwrap_or_else(|| { eprintln!("Error: -d required"); usage(prog); process::exit(1); });
    let load = load_addr.unwrap_or_else(|| { eprintln!("Error: -a required"); usage(prog); process::exit(1); });
    let entry = entry_addr.unwrap_or(load);

    let payload = fs::read(&src).unwrap_or_else(|e| {
        eprintln!("Error reading '{}': {}", src, e);
        process::exit(1);
    });

    let header = Stm32Header::new(&payload, load, entry, binary_type);
    let header_bytes = header.to_bytes();

    assert_eq!(header_bytes.len(), HEADER_SIZE, "BUG: header size mismatch");

    let mut out = fs::File::create(&dst).unwrap_or_else(|e| {
        eprintln!("Error creating '{}': {}", dst, e);
        process::exit(1);
    });

    out.write_all(&header_bytes).unwrap();
    out.write_all(&payload).unwrap();

    let total = HEADER_SIZE + payload.len();
    println!("Created {dst}");
    println!("  header  = {HEADER_SIZE} B");
    println!("  payload = {} B  ({:.1} KB)", payload.len(), payload.len() as f64 / 1024.0);
    println!("  total   = {total} B  ({:.1} KB)", total as f64 / 1024.0);
    println!("  load    = 0x{load:08X}");
    println!("  entry   = 0x{entry:08X}");
    println!("  type    = 0x{binary_type:02X}");
    println!("  cksum   = 0x{:08X}", header.image_checksum);
}
