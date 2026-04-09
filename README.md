# BCB100_Mujina — Custom Mining OS for Braiins BCB100

A custom Debian-based Linux OS for the **Braiins BCB100 control board** (STM32MP157C),
integrating the **Mujina** open-source Bitcoin mining firmware. All control tools are
written in **Rust**.

---

## Hardware

| Component    | Details                                              |
|--------------|------------------------------------------------------|
| SoC          | STM32MP157CAB3 — 2× ARM Cortex-A7 @ 650 MHz + M4   |
| RAM          | 256 MB DDR3                                          |
| Storage      | 4 GB eMMC (Alliance Memory)                          |
| Ethernet     | Microchip 10/100 PHY                                 |
| USB          | USB OTG (hashboard communication + DFU flashing)    |
| I2C          | Bitmain APW PSU control (bus 1, addr 0x26)           |
| UART         | 4× hashboard slots via ttySTM1-4 → /dev/hb0-hb3     |
| Hashboards   | 4 slots (HB0–HB3), ASIC auto-detected by Mujina     |

---

## Software Stack

```
┌──────────────────────────────────────────────────┐
│     Mujina Miner (Rust/Tokio, 256foundation)     │  ← Auto-detects ASIC type per slot
│     hb-manager  (Rust) — GPIO slot monitor       │  ← REST :8082, GPIO detect/reset
│     psu-ctrl    (Rust) — Bitmain APW I2C daemon  │  ← REST :8081, voltage + watchdog
├──────────────────────────────────────────────────┤
│        Debian GNU/Linux (bookworm/armhf)          │
├──────────────────────────────────────────────────┤
│     Linux Kernel (braiins/linux-stm, 5.15)        │
├──────────────────────────────────────────────────┤
│     U-Boot SSBL (braiins/u-boot-stm)              │
├──────────────────────────────────────────────────┤
│     TF-A BL2 (ARM Trusted Firmware — STM32 fmt)   │
└──────────────────────────────────────────────────┘
         STM32MP157 ROM Bootloader (fixed)
```

---

## Repository Layout

```
bcb100-os/
├── scripts/
│   ├── 01_wsl_setup.sh        # Install deps + Rust toolchain
│   ├── 02_clone_repos.sh      # Clone braiins repos + Mujina
│   ├── 03_build_bootloader.sh # Build TF-A + U-Boot → .stm32
│   ├── 04_build_kernel.sh     # Build Linux kernel → uImage + DTB
│   ├── 05_build_rootfs.sh     # Debian debootstrap + services
│   ├── 06_build_mujina.sh     # Cross-compile Mujina + Rust tools
│   ├── 07_assemble_image.sh   # GPT image assembly (3.8 GB)
│   └── 08_flash.sh            # DD to eMMC / SD card
│
├── tools/
│   ├── stm32image/            # Rust: STM32MP1 binary header tool
│   ├── hb-manager/            # Rust: hashboard GPIO monitor + REST API
│   └── psu-ctrl/              # Rust: Bitmain APW I2C daemon + REST API
│
└── configs/
    ├── mujina/
    │   ├── hardware.toml      # GPIO/UART/I2C layout (from DTS)
    │   ├── miner.toml         # Mujina pool + board config
    │   ├── hb_manager.service # systemd unit
    │   └── psu.service        # systemd unit
    └── openwrt/
```

---

## Build (WSL2 / Ubuntu 24.04)

```bash
# Clone this repo
git clone https://github.com/aadhi1014/BCB100_Mujina.git
cd BCB100_Mujina/bcb100-os

chmod +x scripts/*.sh

# 1. Install deps + Rust armhf cross-compile target
./scripts/01_wsl_setup.sh

# 2. Clone braiins forks + Mujina
source ~/.bcb100_env
./scripts/02_clone_repos.sh

# 3–4. Build bootloader + kernel
./scripts/03_build_bootloader.sh
./scripts/04_build_kernel.sh

# 5. Build Debian rootfs
sudo ./scripts/05_build_rootfs.sh

# 6. Cross-compile Mujina + Rust tools
./scripts/06_build_mujina.sh

# 7. Assemble 3.8 GB flashable image
sudo ./scripts/07_assemble_image.sh
```

---

## Disk Image Layout

```
bcb100-custom-os.img  (3.8 GB)

Part  Name    FS       Size     Content
───────────────────────────────────────────────────────
 1    fsbl1   raw      256 KB   TF-A BL2 (STM32 format, backup 1)
 2    fsbl2   raw      256 KB   TF-A BL2 (STM32 format, backup 2)
 3    ssbl    raw      2 MB     U-Boot SSBL
 4    boot    FAT32    64 MB    uImage, bcb100.dtb, boot.scr
 5    rootfs  ext4     ~3.7 GB  Debian + Mujina + Rust tools
```

---

## Rust Tools

### stm32image
Adds the 256-byte STM32MP1 header to a raw binary → `.stm32` ready for ROM flashing.
```bash
stm32image -s bl2.bin -d tf-a.stm32 -a 0x2FFC2500 -t 0x10
```

### hb-manager
Polls hashboard detect GPIOs (libgpiod), exposes REST API on `:8082`.
Falls back to serial-device-existence detection when GPIO is unavailable (QEMU/dev).

```bash
# GPIO layout (from stm32mp157c-ii1-am2.dts)
# HB0: detect PD4, reset PD10 (active-low)
# HB1: detect PG10, reset PF9
# HB2: detect PE10, reset PF8
# HB3: detect PE13, reset PE11

curl http://board:8082/status       # all 4 slots
curl http://board:8082/present      # bitmask of connected boards
curl -X POST http://board:8082/reset/0   # reset HB0
```

### psu-ctrl
Implements the Bitmain APW I2C protocol (`[0x55][0xAA]` framing), exposes REST API on `:8081`.

```bash
curl http://board:8081/status
curl -X POST http://board:8081/voltage/1210   # set 12.10 V
curl -X POST http://board:8081/watchdog/pet
```

---

## Mujina Miner

Mujina **auto-detects** the ASIC type on each hashboard slot. No driver assignment needed.
It spawns a dedicated instance per detected slot.

Configure pool credentials in `/etc/mujina/miner.toml` or via environment:
```bash
export MUJINA_POOL_URL="stratum+tcp://pool.braiins.com:3333"
export MUJINA_POOL_USER="YOUR_WALLET.worker1"
export MUJINA_POOL_PASS="x"
```

REST API on `:7785`:
```bash
curl http://board:7785/api/v1/stats
curl http://board:7785/api/v1/boards
```

---

## QEMU Emulation

Test the image without hardware:

```bash
# Extract zImage from uImage
dd if=output/uImage of=/tmp/zImage bs=64 skip=1

qemu-system-arm \
    -machine virt -cpu cortex-a7 -m 256M \
    -kernel /tmp/zImage \
    -append "console=ttyAMA0,115200 root=/dev/vda5 rootfstype=ext4 rw rootwait" \
    -drive file=output/bcb100-custom-os.img,format=raw,if=none,id=hd0 \
    -device virtio-blk-device,drive=hd0 \
    -nographic -net nic,model=virtio -net user

# Login: root / bcb100admin
```

In QEMU:
- `hb-manager` runs and falls back to serial-port-existence detection
- `psu-ctrl` exits (no I2C hardware) — expected
- `mujina-miner` starts but pools are unreachable — expected

---

## Flash to eMMC

```bash
# From SD card boot on the board:
dd if=/tmp/bcb100-custom-os.img of=/dev/mmcblk0 bs=4M status=progress
sync
```

---

## First Boot Checklist

- [ ] Serial console works — 115200 8N1 on ttySTM0
- [ ] Login: `root` / `bcb100admin` → **change password immediately**
- [ ] Network: `ip addr` shows eth0 with DHCP lease
- [ ] `systemctl status hb-manager` — active
- [ ] `systemctl status psu-ctrl` — active (requires PSU on I2C bus 1)
- [ ] `systemctl status mujina-miner` — active
- [ ] Edit `/etc/mujina/miner.toml` with your pool credentials
- [ ] `systemctl restart mujina-miner`

---

## Source Repositories

| Repo                    | Purpose                               |
|-------------------------|---------------------------------------|
| `braiins/BCB100`        | Schematics, DTS, hardware configs     |
| `braiins/u-boot-stm`    | U-Boot for STM32MP157                 |
| `braiins/linux-stm`     | Linux kernel with BCB100 drivers      |
| `256foundation/mujina`  | Open-source Bitcoin mining firmware   |

---

## License

- Hardware design (BCB100): CERN-OHL-S v2
- Braiins software components: GPLv3
- Mujina: MIT
- Custom OS scripts and Rust tools in this repo: MIT
