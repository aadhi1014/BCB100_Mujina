#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 7: Assemble Flashable SD/eMMC Image
# =============================================================================
# Assembles all build artifacts into a single flashable disk image.
#
# Partition layout (STM32MP157 / BCB100):
#
#   Offset       Size     Partition   FS       Content
#   ─────────────────────────────────────────────────────
#   0x00000000   128KB    (raw)       -        MBR / GPT header
#   0x00004400   256KB    fsbl1       -        TF-A BL2 binary (.stm32)
#   0x00044400   256KB    fsbl2       -        TF-A BL2 backup copy
#   0x00084400   2MB      ssbl        -        U-Boot SSB (.stm32)
#   0x00304400   64MB     boot        FAT32    Kernel uImage + DTB
#   0x04304400   ~3.7GB   rootfs      ext4     Debian rootfs + Mujina
#
# Runtime memory map (BCB100 – 256MB DDR):
#   0xC0000000 – 0xCFFFFFFF  →  256 MB DDR (STM32MP157)
#
# Usage (requires root):
#   source ~/.bcb100_env
#   sudo ./07_assemble_image.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

[[ "$(id -u)" -ne 0 ]] && die "Run as root: sudo ./07_assemble_image.sh"
[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env" 2>/dev/null \
    || { BCB100_BUILD_DIR="${HOME}/bcb100-build"; OUTPUT_DIR="${BCB100_BUILD_DIR}/output"; }

OUTPUT_DIR="${OUTPUT_DIR:-${BCB100_BUILD_DIR}/output}"
ROOTFS_DIR="${BCB100_BUILD_DIR}/rootfs"
IMG="${OUTPUT_DIR}/bcb100-custom-os.img"

# Image size: 4GB (matches eMMC)
IMG_SIZE_MB=3800
BOOT_SIZE_MB=64

# ---------------------------------------------------------------------------
# 1. Verify all inputs exist
# ---------------------------------------------------------------------------
log "Verifying build artifacts..."
ERRORS=0

check_file() {
    local f="$1" desc="$2"
    if [[ -f "${f}" ]]; then
        echo -e "  ${GREEN}✓${NC} ${desc}: ${f} ($(du -h "${f}" | cut -f1))"
    else
        echo -e "  ${RED}✗${NC} ${desc}: ${f} MISSING"
        (( ERRORS++ )) || true
    fi
}

# Try to find TF-A binary
TFA_BIN=$(find "${OUTPUT_DIR}" -name "tf-a-*.stm32" 2>/dev/null | head -1)
TFA_BIN="${TFA_BIN:-${OUTPUT_DIR}/tf-a-stm32mp157c-bcb100.stm32}"

# Try to find U-Boot binary
UBOOT_BIN=$(find "${OUTPUT_DIR}" -name "u-boot*.stm32" 2>/dev/null | head -1)
UBOOT_BIN="${UBOOT_BIN:-${OUTPUT_DIR}/u-boot.stm32}"

# Kernel
KERNEL_BIN=""
for k in "${OUTPUT_DIR}/uImage" "${OUTPUT_DIR}/zImage"; do
    [[ -f "${k}" ]] && KERNEL_BIN="${k}" && break
done
KERNEL_BIN="${KERNEL_BIN:-${OUTPUT_DIR}/uImage}"

DTB_BIN="${OUTPUT_DIR}/bcb100.dtb"

check_file "${TFA_BIN}"   "TF-A (FSBL)"
check_file "${UBOOT_BIN}" "U-Boot (SSBL)"
check_file "${KERNEL_BIN}" "Kernel"
check_file "${DTB_BIN}"    "Device Tree"

[[ -d "${ROOTFS_DIR}/etc" ]] \
    && echo -e "  ${GREEN}✓${NC} Rootfs: ${ROOTFS_DIR}" \
    || { echo -e "  ${RED}✗${NC} Rootfs: ${ROOTFS_DIR} MISSING"; (( ERRORS++ )) || true; }

if [[ ${ERRORS} -gt 0 ]]; then
    die "${ERRORS} required file(s) missing. Run previous build steps first."
fi

# ---------------------------------------------------------------------------
# 2. Create raw disk image
# ---------------------------------------------------------------------------
log "Creating disk image (${IMG_SIZE_MB} MB)..."
rm -f "${IMG}"
fallocate -l "${IMG_SIZE_MB}M" "${IMG}" \
    || dd if=/dev/zero of="${IMG}" bs=1M count="${IMG_SIZE_MB}" status=progress

# ---------------------------------------------------------------------------
# 3. Partition the image (GPT layout for STM32MP1)
# ---------------------------------------------------------------------------
log "Creating partition table..."
#
# STM32MP1 boot ROM looks for FSBL at specific LBA offsets.
# Reference: ST AN5510 – STM32MP15 low-level boot
#
# Partition GUIDs for STM32MP1 FSBL/SSBL recognized by ROM:
#   FSBL: 8DA63339-0007-60C0-C436-083AC8230908
#   SSBL: 024DEE41-33E7-11D3-9D69-0008C781F39F  (generic EFI)

sgdisk --zap-all "${IMG}"

# FSBL1 (TF-A copy 1)
sgdisk -n 1:34:545    -t 1:8DA63339-0007-60C0-C436-083AC8230908 \
       -c 1:"fsbl1"   "${IMG}"
# FSBL2 (TF-A copy 2 – redundancy)
sgdisk -n 2:546:1057  -t 2:8DA63339-0007-60C0-C436-083AC8230908 \
       -c 2:"fsbl2"   "${IMG}"
# SSBL (U-Boot)
sgdisk -n 3:1058:5153 -t 3:024DEE41-33E7-11D3-9D69-0008C781F39F \
       -c 3:"ssbl"    "${IMG}"
# Boot (FAT32 with kernel + dtb)
BOOT_START=5154
BOOT_END=$(( BOOT_START + (BOOT_SIZE_MB * 2048) - 1 ))
sgdisk -n 4:${BOOT_START}:${BOOT_END} \
       -t 4:EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 \
       -c 4:"boot"    "${IMG}"
# Rootfs (ext4)
ROOTFS_START=$(( BOOT_END + 1 ))
sgdisk -n 5:${ROOTFS_START}:-1 \
       -t 5:0FC63DAF-8483-4772-8E79-3D69D8477DE4 \
       -c 5:"rootfs"  "${IMG}"

sgdisk --print "${IMG}"

# ---------------------------------------------------------------------------
# 4. Write bootloader binaries to raw partitions
# ---------------------------------------------------------------------------
log "Writing TF-A to FSBL partitions..."

# Get partition start offsets (in bytes)
P1_START=$(sgdisk -i 1 "${IMG}" | grep "First sector:" | awk '{print $3}')
P2_START=$(sgdisk -i 2 "${IMG}" | grep "First sector:" | awk '{print $3}')
P3_START=$(sgdisk -i 3 "${IMG}" | grep "First sector:" | awk '{print $3}')

P1_OFFSET=$(( P1_START * 512 ))
P2_OFFSET=$(( P2_START * 512 ))
P3_OFFSET=$(( P3_START * 512 ))

# Write TF-A to both FSBL partitions (redundant copies)
dd if="${TFA_BIN}" of="${IMG}" bs=512 seek="${P1_START}" conv=notrunc status=none
dd if="${TFA_BIN}" of="${IMG}" bs=512 seek="${P2_START}" conv=notrunc status=none
log "TF-A written to FSBL1 (offset 0x$(printf '%x' ${P1_OFFSET})) and FSBL2."

# Write U-Boot to SSBL partition
dd if="${UBOOT_BIN}" of="${IMG}" bs=512 seek="${P3_START}" conv=notrunc status=none
log "U-Boot written to SSBL (offset 0x$(printf '%x' ${P3_OFFSET}))."

# ---------------------------------------------------------------------------
# 5. Setup loop device for filesystem operations
# ---------------------------------------------------------------------------
log "Mounting image partitions..."
LOOPDEV=$(losetup --find --show --partscan "${IMG}")
info "Loop device: ${LOOPDEV}"

cleanup() {
    log "Cleanup: unmounting and detaching loop..."
    umount "${LOOPDEV}p5" 2>/dev/null || true
    umount "${LOOPDEV}p4" 2>/dev/null || true
    losetup -d "${LOOPDEV}" 2>/dev/null || true
}
trap cleanup EXIT

sleep 1  # wait for partitions to appear

# ---------------------------------------------------------------------------
# 6. Format and populate boot partition (FAT32)
# ---------------------------------------------------------------------------
log "Formatting boot partition..."
mkfs.vfat -F 32 -n "BOOT" "${LOOPDEV}p4"

BOOT_MNT=$(mktemp -d)
mount "${LOOPDEV}p4" "${BOOT_MNT}"

cp -v "${KERNEL_BIN}" "${BOOT_MNT}/uImage"
cp -v "${DTB_BIN}"    "${BOOT_MNT}/bcb100.dtb"

# U-Boot boot script
# BCB100 has 256MB RAM. STM32MP157 DRAM starts at 0xC0000000.
# With 256MB: 0xC0000000 – 0xCFFFFFFF
# Load addresses chosen to avoid kernel/dtb overlap.
cat > "${BOOT_MNT}/boot.cmd" << 'BOOTSCRIPT'
# BCB100 U-Boot boot script
# Board: STM32MP157C + 256MB DDR
# Loads kernel + DTB from FAT partition (p4), boots Debian rootfs (p5)

setenv bootargs "console=ttySTM0,115200 root=/dev/mmcblk0p5 rootfstype=ext4 rw rootwait quiet"

# Load addresses (256MB DDR: 0xC0000000 – 0xCFFFFFFF)
setenv loadaddr  0xC2000000
setenv dtb_addr  0xC8000000

fatload mmc 0:4 ${loadaddr} uImage
fatload mmc 0:4 ${dtb_addr} bcb100.dtb

bootm ${loadaddr} - ${dtb_addr}
BOOTSCRIPT

# Compile boot script
if command -v mkimage &>/dev/null; then
    mkimage -C none -A arm -T script -d "${BOOT_MNT}/boot.cmd" "${BOOT_MNT}/boot.scr"
    log "U-Boot boot script compiled."
else
    warn "mkimage not found – boot.scr not compiled. Install u-boot-tools."
fi

umount "${BOOT_MNT}"
rmdir "${BOOT_MNT}"
log "Boot partition populated."

# ---------------------------------------------------------------------------
# 7. Format and populate rootfs partition (ext4)
# ---------------------------------------------------------------------------
log "Formatting rootfs partition (ext4)..."
mkfs.ext4 -L "rootfs" -F "${LOOPDEV}p5"

ROOTFS_MNT=$(mktemp -d)
mount "${LOOPDEV}p5" "${ROOTFS_MNT}"

log "Copying rootfs (this takes a while for ~300MB)..."
# rsync preserves symlinks, permissions, devices
rsync -aAX --progress "${ROOTFS_DIR}/" "${ROOTFS_MNT}/"

# Install all ARM Rust binaries into rootfs
for bin in minerd minercli miner hb-manager psu-ctrl; do
    if [[ -f "${OUTPUT_DIR}/${bin}" ]]; then
        install -Dm755 "${OUTPUT_DIR}/${bin}" "${ROOTFS_MNT}/usr/bin/${bin}"
        log "  Installed: ${bin} ($(du -h "${OUTPUT_DIR}/${bin}" | cut -f1))"
    else
        [[ "${bin}" == "minerd" ]] && warn "${bin} missing from output — run 06_build_mujina.sh"
    fi
done

umount "${ROOTFS_MNT}"
rmdir "${ROOTFS_MNT}"
log "Rootfs partition populated."

# Detach loop
losetup -d "${LOOPDEV}"
trap - EXIT

# ---------------------------------------------------------------------------
# 8. Compress image for distribution
# ---------------------------------------------------------------------------
log "Compressing image..."
COMPRESSED="${IMG%.img}.img.xz"
xz -T0 -9 -k "${IMG}" -c > "${COMPRESSED}" \
    && log "Compressed: ${COMPRESSED} ($(du -h "${COMPRESSED}" | cut -f1))" \
    || warn "Compression failed – use uncompressed image."

# ---------------------------------------------------------------------------
# 9. Generate SHA256 checksum
# ---------------------------------------------------------------------------
sha256sum "${IMG}" > "${IMG}.sha256"
log "SHA256: $(cat "${IMG}.sha256")"

echo ""
log "Image assembly complete!"
echo ""
echo -e "  ${CYAN}Image:      ${IMG}${NC}"
echo -e "  ${CYAN}Compressed: ${COMPRESSED:-N/A}${NC}"
echo -e "  ${CYAN}SHA256:     ${IMG}.sha256${NC}"
echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Image ready!${NC}"
echo -e "${GREEN} Next step:  ./08_flash.sh  (to flash to SD/eMMC)${NC}"
echo -e "${GREEN}============================================================${NC}"
