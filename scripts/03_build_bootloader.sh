#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 3: Build Bootloader (TF-A + U-Boot)
# =============================================================================
# Builds ARM Trusted Firmware (TF-A) and U-Boot for the BCB100 (STM32MP157).
#
# Boot chain:  ROM → FSBL (TF-A BL2) → SSBL (U-Boot) → Kernel
#
# Usage:
#   source ~/.bcb100_env
#   ./03_build_bootloader.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

# ---------------------------------------------------------------------------
# Load environment
# ---------------------------------------------------------------------------
[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env"

CROSS="${CROSS_COMPILE}"   # arm-linux-gnueabihf-
JOBS="${NPROC:-4}"

# ---------------------------------------------------------------------------
# 1. Build TF-A (Trusted Firmware-A) as FSBL
# ---------------------------------------------------------------------------
# TF-A BL2 is the First Stage Bootloader on STM32MP1.
# The source is from ST's upstream TF-A with STM32MP1 support.
# braiins/u-boot-stm includes a prebuilt tf-a, OR you can build it separately.
#
# If braiins/u-boot-stm already ships the tf-a binary, we just use it.
# If not, we clone ST's TF-A repo.

TFA_DIR="${BCB100_BUILD_DIR}/trusted-firmware-a"
TFA_OUT="${TFA_DIR}/build/stm32mp1"

build_tfa() {
    log "Building TF-A (FSBL)..."

    if [[ ! -d "${TFA_DIR}/.git" ]]; then
        log "Cloning ST TF-A..."
        git clone --depth=1 \
            https://git.trustedfirmware.org/TF-A/trusted-firmware-a.git \
            "${TFA_DIR}"
    fi

    cd "${TFA_DIR}"

    # BCB100 = STM32MP157C board
    # dtb: stm32mp157c-bcb100 — if not present, use stm32mp157c-ev1 as base
    # and we overlay with BCB100 device tree in the next step.
    local DTB_TARGET="stm32mp157c-ev1"

    # Check if BCB100 dts exists in braiins linux-stm
    BCB100_DTS="${LINUX_DIR}/arch/arm/boot/dts/stm32mp157c-bcb100.dts"
    if [[ -f "${BCB100_DTS}" ]]; then
        # Extract just the board name for TF-A
        DTB_TARGET="stm32mp157c-bcb100"
        info "Using BCB100-specific DTS: ${DTB_TARGET}"
    else
        warn "BCB100 DTS not found yet; using stm32mp157c-ev1 placeholder for TF-A."
        warn "After building the kernel, rebuild TF-A with the correct DTB."
    fi

    make -j"${JOBS}" \
        CROSS_COMPILE="${CROSS}" \
        PLAT=stm32mp1 \
        ARCH=aarch32 \
        ARM_ARCH_MAJOR=7 \
        AARCH32_SP=sp_min \
        STM32MP_SDMMC=1 \
        STM32MP_EMMC=1 \
        STM32MP_RAW_NAND=0 \
        STM32MP_SPI_NAND=0 \
        STM32MP_SPI_NOR=0 \
        DTB_FILE_NAME="${DTB_TARGET}.dtb" \
        bl2 dtbs

    # Outputs:
    #   build/stm32mp1/release/tf-a-stm32mp157c-*.stm32  (for eMMC/SD)
    TFA_BINARY="${TFA_OUT}/release/tf-a-${DTB_TARGET}.stm32"
    [[ -f "${TFA_BINARY}" ]] \
        && log "TF-A built: ${TFA_BINARY}" \
        || warn "Expected TF-A binary not found at ${TFA_BINARY} – check build output."

    # If TF-A produced .stm32 natively, copy them. Otherwise wrap the raw binary.
    if compgen -G "${TFA_OUT}/release/tf-a-*.stm32" > /dev/null 2>&1; then
        cp -v "${TFA_OUT}"/release/tf-a-*.stm32 "${OUTPUT_DIR}/"
    elif [[ -f "${TFA_OUT}/release/bl2.bin" ]]; then
        warn "TF-A did not produce .stm32 — wrapping bl2.bin with stm32image..."
        stm32image \
            -s "${TFA_OUT}/release/bl2.bin" \
            -d "${OUTPUT_DIR}/tf-a-${DTB_TARGET}.stm32" \
            -a 0x2FFC2500 \
            -e 0x2FFC2500 \
            -t 0x10
        log "Wrapped: ${OUTPUT_DIR}/tf-a-${DTB_TARGET}.stm32"
    else
        warn "No TF-A binary found to copy or wrap."
    fi
}

# ---------------------------------------------------------------------------
# 2. Build U-Boot (SSBL)
# ---------------------------------------------------------------------------
build_uboot() {
    log "Building U-Boot (SSBL)..."

    cd "${UBOOT_DIR}"

    # Check if BCB100 defconfig exists
    BCB100_DEFCONFIG="bcb100_defconfig"
    FALLBACK_DEFCONFIG="stm32mp15_trusted_defconfig"

    if [[ -f "configs/${BCB100_DEFCONFIG}" ]]; then
        DEFCONFIG="${BCB100_DEFCONFIG}"
        log "Using BCB100 U-Boot defconfig"
    else
        DEFCONFIG="${FALLBACK_DEFCONFIG}"
        warn "BCB100 defconfig not found; using ${FALLBACK_DEFCONFIG}"
        warn "You may need to customise board/st/stm32mp1/ for BCB100."
    fi

    # Configure
    make \
        CROSS_COMPILE="${CROSS}" \
        ARCH=arm \
        "${DEFCONFIG}"

    # Enable eMMC boot + networking + USB in config if not default
    # (these are usually on by default for STM32MP1 configs)

    # Build
    make -j"${JOBS}" \
        CROSS_COMPILE="${CROSS}" \
        ARCH=arm \
        DEVICE_TREE=stm32mp157c-bcb100 \
        all

    # Outputs
    UBOOT_BIN="${UBOOT_DIR}/u-boot.stm32"
    [[ -f "${UBOOT_BIN}" ]] \
        && log "U-Boot binary: ${UBOOT_BIN}" \
        || { UBOOT_BIN="${UBOOT_DIR}/u-boot-nodtb.bin"; warn "u-boot.stm32 not found; check SSBL packaging."; }

    # Copy .stm32 if produced; otherwise wrap the raw u-boot.bin
    if compgen -G "${UBOOT_DIR}/u-boot*.stm32" > /dev/null 2>&1; then
        cp -v "${UBOOT_DIR}"/u-boot*.stm32 "${OUTPUT_DIR}/"
    elif [[ -f "${UBOOT_DIR}/u-boot.bin" ]]; then
        warn "u-boot.stm32 not built — wrapping u-boot.bin with stm32image..."
        stm32image \
            -s "${UBOOT_DIR}/u-boot.bin" \
            -d "${OUTPUT_DIR}/u-boot.stm32" \
            -a 0xC0100000 \
            -e 0xC0100000 \
            -t 0x00
        log "Wrapped: ${OUTPUT_DIR}/u-boot.stm32"
    else
        warn "No U-Boot binary found to copy or wrap."
    fi

    log "U-Boot build done."
}

# ---------------------------------------------------------------------------
# 3. Build SPL / FSBL if using braiins u-boot-stm all-in-one
# ---------------------------------------------------------------------------
# braiins/u-boot-stm might combine TF-A BL2 + SSBL in one build.
# Try that first, fall back to separate TF-A.
build_uboot_with_tfa() {
    log "Attempting combined TF-A+U-Boot build via braiins/u-boot-stm..."

    cd "${UBOOT_DIR}"

    # List available defconfigs to detect BCB100 specific one
    info "Available defconfigs matching 'stm32' or 'bcb':"
    ls configs/ | grep -Ei "stm32|bcb" || true

    BCB100_DEFCONFIG=""
    for cfg in configs/bcb100_defconfig configs/stm32mp15_bcb100_defconfig \
               configs/bcb100-trusted_defconfig; do
        if [[ -f "${cfg}" ]]; then
            BCB100_DEFCONFIG="${cfg##configs/}"
            break
        fi
    done

    if [[ -z "${BCB100_DEFCONFIG}" ]]; then
        warn "No BCB100-specific U-Boot defconfig found."
        warn "Using stm32mp15_trusted_defconfig – eMMC + SD should still work."
        BCB100_DEFCONFIG="stm32mp15_trusted_defconfig"
    fi

    make CROSS_COMPILE="${CROSS}" ARCH=arm "${BCB100_DEFCONFIG}"
    make -j"${JOBS}" CROSS_COMPILE="${CROSS}" ARCH=arm all

    # Copy all .stm32 files if present; wrap raw binaries if not
    if compgen -G "${UBOOT_DIR}/*.stm32" > /dev/null 2>&1; then
        find "${UBOOT_DIR}" -maxdepth 1 -name "*.stm32" -exec cp -v {} "${OUTPUT_DIR}/" \;
    else
        warn "No .stm32 files produced — wrapping raw binaries with stm32image..."
        [[ -f "${UBOOT_DIR}/spl/u-boot-spl.bin" ]] && \
            stm32image -s "${UBOOT_DIR}/spl/u-boot-spl.bin" \
                       -d "${OUTPUT_DIR}/tf-a-stm32mp157c-bcb100.stm32" \
                       -a 0x2FFC2500 -e 0x2FFC2500 -t 0x10
        [[ -f "${UBOOT_DIR}/u-boot.bin" ]] && \
            stm32image -s "${UBOOT_DIR}/u-boot.bin" \
                       -d "${OUTPUT_DIR}/u-boot.stm32" \
                       -a 0xC0100000 -e 0xC0100000 -t 0x00
    fi

    log "U-Boot (braiins) build done."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
[[ -d "${UBOOT_DIR}/.git" ]] || die "U-Boot repo missing. Run 02_clone_repos.sh first."
mkdir -p "${OUTPUT_DIR}"

# Prefer the combined braiins build; if it fails, fall back to separate builds
if build_uboot_with_tfa; then
    log "Combined bootloader build succeeded."
else
    warn "Combined build failed; falling back to separate TF-A + U-Boot builds."
    build_tfa
    build_uboot
fi

echo ""
log "Bootloader artifacts in ${OUTPUT_DIR}:"
ls -lh "${OUTPUT_DIR}"/*.stm32 "${OUTPUT_DIR}"/*.bin 2>/dev/null || true

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Bootloader ready!${NC}"
echo -e "${GREEN} Next step:  ./04_build_kernel.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
