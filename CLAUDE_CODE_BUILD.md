# BCB100 Custom OS — Claude Code Build Instructions

These instructions are for running the build inside **Claude Code** on a Linux machine
(Ubuntu 22.04 / 24.04 or Debian 12). Claude Code can execute all the build steps
autonomously using its bash tool.

---

## How to use Claude Code to build this project

Open Claude Code in your Linux terminal, point it at this folder, and paste one of
the prompts below. Claude Code will run the bash commands, fix any errors it hits,
and build the image end-to-end.

```bash
# Open Claude Code in the project folder
cd ~/bcb100-os
claude
```

---

## Prompt to give Claude Code

Paste this into Claude Code after opening it:

```
You are building a custom Linux OS image for the Braiins BCB100 mining control board
(STM32MP157C SoC, 2GB DDR4, 4GB eMMC). All build scripts are in ./scripts/.

Please do the following steps in order, running each script and fixing any errors:

1. Run scripts/01_wsl_setup.sh to install all host build dependencies
   (ARM cross-compiler, Rust, Python packages, debootstrap).
   After it completes, source ~/.bcb100_env before continuing.

2. Run scripts/02_clone_repos.sh to clone all required git repositories:
   braiins/BCB100, braiins/linux-stm, braiins/u-boot-stm, braiins/openwrt,
   braiins/bos-build, braiins/bos-assets, 256foundation/mujina.

3. Run scripts/03_build_bootloader.sh to build TF-A (FSBL) and U-Boot (SSBL)
   for the STM32MP157.

4. Run scripts/04_build_kernel.sh to build the Linux kernel with BCB100-specific
   config including LPAE for 2GB RAM, GPIO char device for hashboard detect/reset,
   and ttySTM1/2/3 for hashboard serial ports.

5. Run sudo scripts/05_build_rootfs.sh to build a Debian bookworm/armhf rootfs
   with Mujina, the hashboard manager (hb_manager.py), and the Bitmain PSU
   controller (psu_controller.py) pre-installed.

6. Run scripts/06_build_mujina.sh to cross-compile the Mujina Rust miner
   for armv7-unknown-linux-gnueabihf.

7. Run sudo scripts/07_assemble_image.sh to assemble the complete flashable
   GPT disk image (bcb100-custom-os.img).

After each step, confirm the key output files exist before moving to the next step.
If a build fails, diagnose the error, fix it, and retry.
Report the final image location and SHA256 when done.
```

---

## Step-by-step alternative (if you want to run manually)

If you prefer to run steps one at a time in Claude Code, use these individual prompts:

### Step 1 — Install tools
```
Run ./scripts/01_wsl_setup.sh and fix any errors.
Then verify: arm-linux-gnueabihf-gcc, dtc, mkimage, rustc, debootstrap are all available.
```

### Step 2 — Clone repos
```
Source ~/.bcb100_env then run ./scripts/02_clone_repos.sh.
Verify ~/bcb100-build/ contains: BCB100, linux-stm, u-boot-stm, openwrt, mujina.
```

### Step 3 — Bootloader
```
Run ./scripts/03_build_bootloader.sh.
Verify ~/bcb100-build/output/ contains tf-a-*.stm32 and u-boot*.stm32.
```

### Step 4 — Kernel
```
Run ./scripts/04_build_kernel.sh.
Verify ~/bcb100-build/output/uImage and bcb100.dtb exist.
Check that CONFIG_GPIO_CDEV and CONFIG_ARM_LPAE are set in the kernel config.
```

### Step 5 — Root filesystem
```
Run sudo ./scripts/05_build_rootfs.sh.
Verify ~/bcb100-build/rootfs/etc/mujina/ contains:
  miner.toml, hardware.toml, hb_manager.py, psu_controller.py
Verify ~/bcb100-build/rootfs/etc/systemd/system/ contains:
  mujina-miner.service, hb-manager.service, psu-ctrl.service
```

### Step 6 — Mujina
```
Run ./scripts/06_build_mujina.sh.
Verify ~/bcb100-build/output/minerd exists and is an ARM binary:
  file ~/bcb100-build/output/minerd   (should say "ARM, EABI5")
```

### Step 7 — Assemble image
```
Run sudo ./scripts/07_assemble_image.sh.
Verify ~/bcb100-build/output/bcb100-custom-os.img exists.
Print its size and SHA256.
```

---

## Hardware pin mapping — update before first boot

After the image is built, **edit `/etc/mujina/hardware.toml`** on the board to set
the correct GPIO chip and line numbers for your BCB100 revision.

Find the real pin numbers using the BCB100 open hardware schematic:
https://github.com/braiins/BCB100

On the running board:
```bash
gpiodetect                  # list all gpiochip devices
gpioinfo gpiochip2          # show all lines on GPIOC
cat /sys/kernel/debug/gpio  # full kernel GPIO table
```

Then update each slot's detect_chip/detect_line/reset_chip/reset_line in
`/etc/mujina/hardware.toml` and restart:
```bash
systemctl restart hb-manager
```

---

## Service startup order on boot

```
systemd
  └── hb-manager.service       ← starts first: polls detect GPIOs, asserts reset
        └── mujina-miner.service   ← starts after: reads /dev/hb0-2, mines
              └── psu-ctrl.service ← PSU I2C watchdog + voltage API (port 8081)
```

---

## Quick diagnostics once booted

```bash
# Which hashboard slots have boards inserted?
python3 /etc/mujina/hb_manager.py --detect

# Reset slot 0 (HB1)
python3 /etc/mujina/hb_manager.py --reset 0

# PSU voltage
python3 /etc/mujina/psu_controller.py --bus 1 --addr 0x26 --action status

# Mujina logs
journalctl -u mujina-miner -f

# Hashboard manager logs
journalctl -u hb-manager -f

# All three services
systemctl status mujina-miner hb-manager psu-ctrl
```
