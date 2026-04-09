#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 8: Flash Image to SD Card or eMMC
# =============================================================================
# Two flashing methods:
#
#   Method A – SD Card (recommended for first boot / recovery)
#     Flash image to an SD card, insert into BCB100, boot from SD,
#     then write to internal eMMC using Method B.
#
#   Method B – eMMC via STM32CubeProgrammer / DFU (USB)
#     Boot BCB100 into DFU mode, flash directly to eMMC over USB.
#
#   Method C – eMMC from running Linux on BCB100
#     If BCB100 is already booted (e.g. from SD), dd the image to /dev/mmcblk0.
#
# Usage:
#   ./08_flash.sh [--sd /dev/sdX] [--dfu] [--emmc-from-sd]
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env" 2>/dev/null \
    || { BCB100_BUILD_DIR="${HOME}/bcb100-build"; OUTPUT_DIR="${BCB100_BUILD_DIR}/output"; }

IMG="${OUTPUT_DIR}/bcb100-custom-os.img"
[[ -f "${IMG}" ]] || die "Image not found: ${IMG}\nRun 07_assemble_image.sh first."

METHOD=""
SD_DEV=""

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --sd)       METHOD="sd"; SD_DEV="$2"; shift 2 ;;
        --dfu)      METHOD="dfu"; shift ;;
        --emmc-from-sd) METHOD="emmc_from_sd"; shift ;;
        -h|--help)
            echo "Usage: $0 [--sd /dev/sdX] [--dfu] [--emmc-from-sd]"
            exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

# Interactive mode if no method provided
if [[ -z "${METHOD}" ]]; then
    echo ""
    echo -e "${CYAN}Select flashing method:${NC}"
    echo "  1) SD Card (recommended for first boot)"
    echo "  2) DFU / STM32CubeProgrammer (direct eMMC)"
    echo "  3) From running SD boot → write to eMMC"
    read -rp "Choice [1-3]: " choice
    case "${choice}" in
        1) METHOD="sd" ;;
        2) METHOD="dfu" ;;
        3) METHOD="emmc_from_sd" ;;
        *) die "Invalid choice" ;;
    esac
fi

# ===========================================================================
# Method A: Flash to SD Card
# ===========================================================================
flash_sd() {
    [[ "$(id -u)" -ne 0 ]] && die "SD flash requires root (sudo)"

    if [[ -z "${SD_DEV}" ]]; then
        echo ""
        log "Available block devices:"
        lsblk -d -o NAME,SIZE,MODEL,TRAN | grep -v "^loop"
        echo ""
        read -rp "Enter SD card device (e.g. /dev/sdb): " SD_DEV
    fi

    [[ -b "${SD_DEV}" ]] || die "Not a block device: ${SD_DEV}"

    # Safety check – prevent flashing system disk
    ROOT_DEV=$(df / | tail -1 | awk '{print $1}' | sed 's/[0-9]*$//')
    [[ "${SD_DEV}" == "${ROOT_DEV}" ]] && die "DANGER: ${SD_DEV} is your root device!"

    SD_SIZE=$(lsblk -b -d -o SIZE "${SD_DEV}" | tail -1)
    IMG_SIZE=$(stat -c%s "${IMG}")
    info "SD card size: $(( SD_SIZE / 1024 / 1024 )) MB"
    info "Image size:   $(( IMG_SIZE / 1024 / 1024 )) MB"
    [[ ${SD_SIZE} -ge ${IMG_SIZE} ]] || die "SD card too small for image!"

    echo ""
    warn "This will ERASE ${SD_DEV}. Continue? [y/N]"
    read -r confirm
    [[ "${confirm,,}" == "y" ]] || die "Aborted."

    log "Flashing image to ${SD_DEV} ..."
    dd if="${IMG}" of="${SD_DEV}" bs=4M conv=fsync status=progress
    sync

    log "Verifying..."
    dd if="${SD_DEV}" bs=4M count=$(( IMG_SIZE / 4194304 + 1 )) 2>/dev/null \
        | sha256sum | cut -d' ' -f1 > /tmp/sd_hash.txt
    cat "${IMG}.sha256" | cut -d' ' -f1 > /tmp/img_hash.txt

    if diff /tmp/sd_hash.txt /tmp/img_hash.txt &>/dev/null; then
        log "✓ Verification passed!"
    else
        warn "Verification mismatch – try reflashing."
    fi

    echo ""
    log "Flash complete!"
    echo ""
    echo -e "${CYAN}Next steps:${NC}"
    echo "  1. Safely eject the SD card"
    echo "  2. Insert it into the BCB100 SD slot"
    echo "  3. Power on the BCB100"
    echo "  4. Connect via serial console (ttySTM0, 115200 8N1)"
    echo "     or SSH after DHCP assigns an IP"
    echo "  5. Login: root / bcb100admin (CHANGE THIS!)"
    echo ""
    echo -e "  To copy to eMMC after first boot:"
    echo -e "  ${CYAN}ssh root@<board-ip> 'dd if=/dev/mmcblk1 of=/dev/mmcblk0 bs=4M status=progress && sync'${NC}"
    echo -e "  (mmcblk1 = SD, mmcblk0 = eMMC – verify with lsblk on the board)"
}

# ===========================================================================
# Method B: DFU via STM32CubeProgrammer
# ===========================================================================
flash_dfu() {
    cat << 'DFU_INSTRUCTIONS'
╔══════════════════════════════════════════════════════════════════╗
║  BCB100 DFU Flash via STM32CubeProgrammer                       ║
╠══════════════════════════════════════════════════════════════════╣
║                                                                  ║
║  Prerequisites on Windows:                                       ║
║    1. Install STM32CubeProgrammer from st.com                    ║
║    2. Install ST-Link USB drivers                                ║
║    3. Connect BCB100 via USB OTG cable to your PC                ║
║                                                                  ║
║  On BCB100: Enter DFU mode                                       ║
║    - Hold BOOT0 button while powering on                         ║
║    - OR: short BOOT0 pad and apply power                         ║
║    - BCB100 should appear as "STM32 BOOTLOADER" in Device Manager║
║                                                                  ║
║  Flash commands (Windows CMD / PowerShell):                      ║
║                                                                  ║
║  Option 1 – Full image via STM32CubeProgrammer CLI:              ║
║    STM32_Programmer_CLI.exe -c port=USB1 -d bcb100-custom-os.img ║
║      --erase all                                                 ║
║                                                                  ║
║  Option 2 – Write partitions individually:                       ║
║    STM32_Programmer_CLI.exe -c port=USB1 \                       ║
║      -d tf-a-stm32mp157c-bcb100.stm32  0x00004400 \             ║
║      -d u-boot.stm32                   0x00084400                ║
║                                                                  ║
║  After flashing, remove the BOOT0 jumper and reset.              ║
║                                                                  ║
║  Image location:                                                 ║
DFU_INSTRUCTIONS
    echo "║    ${IMG}"
    echo "╚══════════════════════════════════════════════════════════════════╝"
}

# ===========================================================================
# Method C: Write to eMMC from booted SD card (over SSH)
# ===========================================================================
flash_emmc_from_sd() {
    echo ""
    read -rp "Enter BCB100 IP address: " BOARD_IP

    cat << EMMC_INSTRUCTIONS

Copying image to eMMC on ${BOARD_IP}...

Commands that will be run on the board:
  1. Transfer image via scp (or use USB stick as alternative)
  2. Write image from SD boot

EMMC_INSTRUCTIONS

    # Transfer image to board
    log "Transferring image to board (this may take several minutes)..."
    scp "${IMG}" "root@${BOARD_IP}:/tmp/bcb100-custom-os.img" \
        || die "SCP failed – check SSH access to ${BOARD_IP}"

    # Flash eMMC (mmcblk0 is usually eMMC on BCB100)
    log "Writing image to eMMC on board..."
    ssh "root@${BOARD_IP}" << 'REMOTE_FLASH'
#!/bin/bash
set -e
IMG="/tmp/bcb100-custom-os.img"
EMMC=""

# Identify eMMC device
for dev in /dev/mmcblk0 /dev/mmcblk1; do
    if [[ -b "${dev}" ]]; then
        # eMMC usually has the 'type' attribute = "MMC" (not SD)
        DEVTYPE=$(cat /sys/block/$(basename ${dev})/device/type 2>/dev/null || echo "")
        if [[ "${DEVTYPE}" == "MMC" ]]; then
            EMMC="${dev}"
            break
        fi
    fi
done

if [[ -z "${EMMC}" ]]; then
    # Fallback: if booted from mmcblk1 (SD), write to mmcblk0
    if findmnt / | grep -q mmcblk1; then
        EMMC="/dev/mmcblk0"
    else
        echo "Could not determine eMMC device. Set manually:"
        echo "  dd if=/tmp/bcb100-custom-os.img of=/dev/mmcblkX bs=4M status=progress"
        exit 1
    fi
fi

echo "Writing to eMMC: ${EMMC}"
dd if="${IMG}" of="${EMMC}" bs=4M conv=fsync status=progress
sync
echo "eMMC write complete. Remove SD card and reboot."
REMOTE_FLASH

    log "eMMC flash complete. Remove SD card from BCB100 and reboot."
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
case "${METHOD}" in
    sd)             flash_sd ;;
    dfu)            flash_dfu ;;
    emmc_from_sd)   flash_emmc_from_sd ;;
    *) die "Unknown method: ${METHOD}" ;;
esac
