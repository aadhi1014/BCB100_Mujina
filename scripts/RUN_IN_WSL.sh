#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - WSL Quick Start Runner
# =============================================================================
# Copy this entire bcb100-os folder into your WSL Ubuntu (22.04 or 24.04),
# then run:
#
#   cd ~/bcb100-os
#   chmod +x scripts/*.sh
#   bash scripts/RUN_IN_WSL.sh
#
# This script runs all build steps sequentially and shows progress.
# Estimated total build time: 2-4 hours (kernel takes the longest).
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $*"; }
step() { echo ""; echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"; \
         echo -e "${BOLD}${CYAN} STEP $1: $2${NC}"; \
         echo -e "${BOLD}${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}/.."

echo ""
echo -e "${BOLD}BCB100 Custom OS Builder — Mujina Mining Firmware${NC}"
echo -e "Target: STM32MP157 (BCB100) + Debian bookworm/armhf + Mujina"
echo ""

# ─────────────────────────────────────────────────────────
step 1 "WSL Environment Setup"
# ─────────────────────────────────────────────────────────
bash scripts/01_wsl_setup.sh
source ~/.bcb100_env

# ─────────────────────────────────────────────────────────
step 2 "Clone All Repositories"
# ─────────────────────────────────────────────────────────
bash scripts/02_clone_repos.sh

# ─────────────────────────────────────────────────────────
step 3 "Build Bootloader (TF-A + U-Boot)"
# ─────────────────────────────────────────────────────────
bash scripts/03_build_bootloader.sh

# ─────────────────────────────────────────────────────────
step 4 "Build Linux Kernel (braiins/linux-stm)"
# ─────────────────────────────────────────────────────────
bash scripts/04_build_kernel.sh

# ─────────────────────────────────────────────────────────
step 5 "Build Debian Root Filesystem"
# ─────────────────────────────────────────────────────────
sudo bash scripts/05_build_rootfs.sh

# ─────────────────────────────────────────────────────────
step 6 "Cross-compile Mujina Miner (Rust → ARMv7)"
# ─────────────────────────────────────────────────────────
bash scripts/06_build_mujina.sh

# ─────────────────────────────────────────────────────────
step 7 "Assemble Flashable Image"
# ─────────────────────────────────────────────────────────
sudo bash scripts/07_assemble_image.sh

echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║  BUILD COMPLETE!                                 ║${NC}"
echo -e "${GREEN}╠══════════════════════════════════════════════════╣${NC}"
echo -e "${GREEN}║  Image: ~/bcb100-build/output/bcb100-custom-os.img ║${NC}"
echo -e "${GREEN}╠══════════════════════════════════════════════════╣${NC}"
echo -e "${GREEN}║  Flash to SD card:                               ║${NC}"
echo -e "${GREEN}║    sudo ./scripts/08_flash.sh --sd /dev/sdX      ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "After booting BCB100:"
echo -e "  Serial:  115200 8N1 on ttySTM0"
echo -e "  SSH:     root@<ip>  password: bcb100admin (CHANGE IT!)"
echo -e "  Config:  /etc/mujina/miner.toml"
echo -e "  PSU:     psu-ctrl --bus 1 --addr 0x26 --action status"
echo -e "  Logs:    journalctl -u mujina-miner -f"
