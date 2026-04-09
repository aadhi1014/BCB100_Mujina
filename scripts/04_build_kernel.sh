#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 4: Build Linux Kernel (braiins/linux-stm)
# =============================================================================
# Builds the Linux kernel for BCB100 (STM32MP157).
# braiins/linux-stm is a fork of the upstream STM32 kernel with BCB100-specific
# driver patches (hashboard SPI/UART, PSU I2C, GPIO, etc.)
#
# Usage:
#   source ~/.bcb100_env
#   ./04_build_kernel.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env"

CROSS="${CROSS_COMPILE}"
JOBS="${NPROC:-4}"
KERNEL_OUT="${LINUX_DIR}/build_bcb100"

[[ -d "${LINUX_DIR}/.git" ]] || die "linux-stm repo missing. Run 02_clone_repos.sh first."

mkdir -p "${KERNEL_OUT}"
mkdir -p "${OUTPUT_DIR}"

cd "${LINUX_DIR}"

# ---------------------------------------------------------------------------
# 1. Select or generate defconfig
# ---------------------------------------------------------------------------
log "Selecting kernel defconfig..."

# Try BCB100-specific defconfig first
for cfg in arch/arm/configs/bcb100_defconfig \
            arch/arm/configs/stm32mp157c_bcb100_defconfig \
            arch/arm/configs/multi_v7_defconfig; do
    if [[ -f "${cfg}" ]]; then
        DEFCONFIG="${cfg##arch/arm/configs/}"
        info "Found defconfig: ${DEFCONFIG}"
        break
    fi
done

if [[ -z "${DEFCONFIG:-}" ]]; then
    warn "No BCB100 defconfig found – generating from multi_v7 + STM32 fragments"
    DEFCONFIG="stm32mp1_defconfig"
    make \
        ARCH=arm \
        CROSS_COMPILE="${CROSS}" \
        O="${KERNEL_OUT}" \
        multi_v7_defconfig
fi

make \
    ARCH=arm \
    CROSS_COMPILE="${CROSS}" \
    O="${KERNEL_OUT}" \
    "${DEFCONFIG}"

# ---------------------------------------------------------------------------
# 2. Apply required kernel config options for Mujina + BCB100
# ---------------------------------------------------------------------------
log "Applying required kernel config options..."

# Config fragment file
FRAG="${LINUX_DIR}/configs_bcb100_mujina.fragment"
cat > "${FRAG}" << 'KCONFIG'
# STM32MP1 / BCB100 essentials
CONFIG_ARCH_STM32=y
CONFIG_MACH_STM32MP157=y

# Memory: BCB100 has 2GB RAM
# ARM32 with LPAE (Large Physical Address Extension) enables >1GB access
CONFIG_ARM_LPAE=y
CONFIG_HIGHMEM=y
CONFIG_CMA=y
CONFIG_CMA_SIZE_MBYTES=256
CONFIG_DMA_CMA=y

# eMMC + SD
CONFIG_MMC=y
CONFIG_MMC_SDHCI=y
CONFIG_MMC_SDHCI_ST_SDMMC=y
CONFIG_SDIO_UART=y

# Networking
CONFIG_NET=y
CONFIG_ETHERNET=y
CONFIG_STMMAC_ETH=y
CONFIG_STMMAC_PLATFORM=y
CONFIG_STM32_ETH=y

# USB (for hashboard connections via USB)
CONFIG_USB=y
CONFIG_USB_SUPPORT=y
CONFIG_USB_GADGET=y
CONFIG_USB_EHCI_HCD=y
CONFIG_USB_OTG=y
CONFIG_USB_SERIAL=y
CONFIG_USB_SERIAL_GENERIC=y
CONFIG_USB_SERIAL_CP210X=y
CONFIG_USB_SERIAL_CH341=y
CONFIG_USB_SERIAL_FTDI_SIO=y
CONFIG_USB_ACM=y

# SPI (hashboard SPI bus)
CONFIG_SPI=y
CONFIG_SPI_MASTER=y
CONFIG_SPI_STM32=y
CONFIG_SPI_SPIDEV=y

# I2C (PSU control)
CONFIG_I2C=y
CONFIG_I2C_STM32F7=y
CONFIG_I2C_CHARDEV=y

# UART / Serial — BCB100 hashboard slots use ttySTM1/2/3
# ttySTM0 = console, ttySTM1/2/3 = hashboard UART per connector slot
CONFIG_SERIAL_STM32=y
CONFIG_SERIAL_STM32_CONSOLE=y
CONFIG_SERIAL_DEV_BUS=y
CONFIG_SERIAL_8250=y
CONFIG_SERIAL_8250_CONSOLE=y

# GPIO — BCB100 hashboard connectors: each has Detect GPIO + Reset GPIO
# Uses Linux gpiod character device (required by hb-manager Rust daemon)
CONFIG_GPIOLIB=y
CONFIG_GPIO_CDEV=y              # /dev/gpiochipN — used by gpio-cdev Rust crate
CONFIG_GPIO_CDEV_V1=y           # backwards compat with older gpiod userspace
CONFIG_GPIO_SYSFS=y             # legacy /sys/class/gpio fallback
CONFIG_GPIO_STM32=y
CONFIG_GPIO_STM32_EXTI=y
CONFIG_PINCTRL_STM32MP157=y
# GPIO interrupts for detect signal edge detection (hot-plug)
CONFIG_IRQ_DOMAIN=y
CONFIG_GPIOLIB_IRQCHIP=y

# PWM (fan control)
CONFIG_PWM=y
CONFIG_PWM_STM32=y

# Watchdog
CONFIG_WATCHDOG=y
CONFIG_STM32_WATCHDOG=y

# RTC
CONFIG_RTC_CLASS=y
CONFIG_RTC_DRV_STM32=y

# Filesystems
CONFIG_EXT4_FS=y
CONFIG_EXT4_USE_FOR_EXT2=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_OVERLAY_FS=y
CONFIG_SQUASHFS=y
CONFIG_SQUASHFS_XZ=y
CONFIG_VFAT_FS=y
CONFIG_FAT_DEFAULT_CODEPAGE=437

# Networking protocols needed by Mujina (Stratum v1/v2)
CONFIG_INET=y
CONFIG_IP_PNP=y
CONFIG_IP_PNP_DHCP=y
CONFIG_DNS_RESOLVER=y

# Security / crypto (for Stratum v2 noise protocol)
CONFIG_CRYPTO=y
CONFIG_CRYPTO_AES=y
CONFIG_CRYPTO_SHA256=y
CONFIG_CRYPTO_SHA512=y
CONFIG_CRYPTO_CHACHA20POLY1305=y
CONFIG_CRYPTO_USER_API_HASH=y
CONFIG_CRYPTO_USER_API_SKCIPHER=y

# cgroups + namespaces (lightweight container support)
CONFIG_CGROUPS=y
CONFIG_CGROUP_CPUACCT=y
CONFIG_CGROUP_DEVICE=y
CONFIG_CGROUP_FREEZER=y
CONFIG_CGROUP_NET_PRIO=y
CONFIG_NAMESPACES=y
CONFIG_UTS_NS=y
CONFIG_IPC_NS=y
CONFIG_NET_NS=y

# Debugging (disable for production, enable for dev)
# CONFIG_DEBUG_KERNEL is not set
# CONFIG_KASAN is not set
KCONFIG

# Merge the fragment
./scripts/kconfig/merge_config.sh \
    -m \
    -O "${KERNEL_OUT}" \
    "${KERNEL_OUT}/.config" \
    "${FRAG}" || warn "merge_config.sh failed – using base config"

# Re-run olddefconfig to resolve new symbols
make \
    ARCH=arm \
    CROSS_COMPILE="${CROSS}" \
    O="${KERNEL_OUT}" \
    olddefconfig

# ---------------------------------------------------------------------------
# 3. Build kernel + DTBs + modules
# ---------------------------------------------------------------------------
log "Building kernel image (this takes 10-30 minutes)..."
make -j"${JOBS}" \
    ARCH=arm \
    CROSS_COMPILE="${CROSS}" \
    O="${KERNEL_OUT}" \
    uImage LOADADDR=0xC2000040 \
    dtbs \
    modules

# ---------------------------------------------------------------------------
# 4. Install modules into a staging area
# ---------------------------------------------------------------------------
MODULES_DIR="${OUTPUT_DIR}/modules"
mkdir -p "${MODULES_DIR}"
make \
    ARCH=arm \
    CROSS_COMPILE="${CROSS}" \
    O="${KERNEL_OUT}" \
    INSTALL_MOD_PATH="${MODULES_DIR}" \
    modules_install

log "Modules installed to ${MODULES_DIR}"

# ---------------------------------------------------------------------------
# 5. Copy outputs
# ---------------------------------------------------------------------------
UIMAGE="${KERNEL_OUT}/arch/arm/boot/uImage"
ZIMAGE="${KERNEL_OUT}/arch/arm/boot/zImage"

[[ -f "${UIMAGE}" ]] && cp -v "${UIMAGE}" "${OUTPUT_DIR}/" || true
[[ -f "${ZIMAGE}" ]] && cp -v "${ZIMAGE}" "${OUTPUT_DIR}/" || true

# Copy BCB100 device tree blob
DTB_SRC=""
for dtb in \
    "${KERNEL_OUT}/arch/arm/boot/dts/stm32mp157c-bcb100.dtb" \
    "${KERNEL_OUT}/arch/arm/boot/dts/st/stm32mp157c-bcb100.dtb" \
    "${KERNEL_OUT}/arch/arm/boot/dts/stm32mp157c-ev1.dtb"; do
    if [[ -f "${dtb}" ]]; then
        DTB_SRC="${dtb}"
        break
    fi
done

if [[ -n "${DTB_SRC}" ]]; then
    cp -v "${DTB_SRC}" "${OUTPUT_DIR}/bcb100.dtb"
    log "DTB copied: ${DTB_SRC}"
else
    warn "BCB100 DTB not found – check DTS files in ${LINUX_DIR}/arch/arm/boot/dts/"
fi

echo ""
log "Kernel build output:"
ls -lh "${OUTPUT_DIR}"/uImage "${OUTPUT_DIR}"/zImage "${OUTPUT_DIR}"/bcb100.dtb 2>/dev/null || true

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Kernel ready!${NC}"
echo -e "${GREEN} Next step:  ./05_build_rootfs.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
