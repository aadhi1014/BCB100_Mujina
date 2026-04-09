#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 5: Build Root Filesystem (Debian-based for Mujina)
# =============================================================================
# Creates a minimal Debian (bookworm/armhf) rootfs via debootstrap.
# Mujina firmware is a Debian-based embedded Linux distribution, so we use
# Debian as our userspace rather than the stock OpenWRT.
#
# This rootfs is designed to be minimal (fits in ~300MB on the 4GB eMMC)
# and includes everything Mujina needs to run.
#
# Usage (requires root or sudo):
#   source ~/.bcb100_env
#   sudo ./05_build_rootfs.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

[[ "$(id -u)" -ne 0 ]] && die "This script must be run as root (sudo ./05_build_rootfs.sh)"
[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env" 2>/dev/null \
    || { BCB100_BUILD_DIR="${HOME}/bcb100-build"; OUTPUT_DIR="${BCB100_BUILD_DIR}/output"; }

ROOTFS_DIR="${BCB100_BUILD_DIR}/rootfs"
DEBIAN_RELEASE="bookworm"    # Debian 12 – stable LTS
ARCH="armhf"
MIRROR="http://deb.debian.org/debian"

mkdir -p "${ROOTFS_DIR}"
mkdir -p "${OUTPUT_DIR}"

# ---------------------------------------------------------------------------
# 1. First-stage debootstrap (runs on host, foreign arch)
# ---------------------------------------------------------------------------
if [[ ! -f "${ROOTFS_DIR}/debootstrap/debootstrap" && \
      ! -f "${ROOTFS_DIR}/etc/debian_version" ]]; then
    log "Running debootstrap stage 1 (${DEBIAN_RELEASE}/${ARCH})..."
    debootstrap \
        --arch="${ARCH}" \
        --foreign \
        --include=ca-certificates,apt-transport-https \
        "${DEBIAN_RELEASE}" \
        "${ROOTFS_DIR}" \
        "${MIRROR}"
    log "Stage 1 complete."
else
    info "Stage 1 already done – skipping."
fi

# ---------------------------------------------------------------------------
# 2. Copy QEMU static binary for arm execution on x86 host
# ---------------------------------------------------------------------------
log "Setting up QEMU for armhf chroot..."
cp /usr/bin/qemu-arm-static "${ROOTFS_DIR}/usr/bin/" 2>/dev/null \
    || { apt-get install -y qemu-user-static binfmt-support; \
         cp /usr/bin/qemu-arm-static "${ROOTFS_DIR}/usr/bin/"; }
update-binfmts --enable qemu-arm 2>/dev/null || true

# ---------------------------------------------------------------------------
# 3. Second-stage debootstrap (runs inside chroot via QEMU)
# ---------------------------------------------------------------------------
if [[ -f "${ROOTFS_DIR}/debootstrap/debootstrap" ]]; then
    log "Running debootstrap stage 2 (inside chroot)..."
    chroot "${ROOTFS_DIR}" /debootstrap/debootstrap --second-stage
    log "Stage 2 complete."
fi

# ---------------------------------------------------------------------------
# 4. Configure the chroot: sources, timezone, locale, hostname
# ---------------------------------------------------------------------------
log "Configuring rootfs..."

# APT sources
cat > "${ROOTFS_DIR}/etc/apt/sources.list" << EOF
deb ${MIRROR} ${DEBIAN_RELEASE} main contrib non-free non-free-firmware
deb ${MIRROR} ${DEBIAN_RELEASE}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${DEBIAN_RELEASE}-security main contrib non-free non-free-firmware
EOF

# Hostname
echo "bcb100" > "${ROOTFS_DIR}/etc/hostname"

# Hosts file
cat > "${ROOTFS_DIR}/etc/hosts" << EOF
127.0.0.1    localhost
127.0.1.1    bcb100
::1          localhost ip6-localhost ip6-loopback
EOF

# Network interface (DHCP on eth0)
mkdir -p "${ROOTFS_DIR}/etc/network"
cat > "${ROOTFS_DIR}/etc/network/interfaces" << EOF
# Loopback
auto lo
iface lo inet loopback

# Primary Ethernet
auto eth0
iface eth0 inet dhcp
    metric 100
EOF

# fstab — BCB100 has 256MB RAM; keep tmpfs sizes conservative
cat > "${ROOTFS_DIR}/etc/fstab" << EOF
# <file system>  <mount point>  <type>    <options>                   <dump>  <pass>
/dev/mmcblk0p5   /              ext4      errors=remount-ro           0       1
/dev/mmcblk0p4   /boot          vfat      defaults,noatime            0       2
none             /tmp           tmpfs     defaults,size=32m           0       0
none             /var/log       tmpfs     defaults,size=32m           0       0
none             /var/tmp       tmpfs     defaults,size=16m           0       0
none             /dev/shm       tmpfs     defaults,size=32m           0       0
EOF

# ---------------------------------------------------------------------------
# 5. Install packages inside chroot
# ---------------------------------------------------------------------------
log "Installing packages in chroot (this takes a while)..."

# Mount pseudo-filesystems
mount -t proc  proc  "${ROOTFS_DIR}/proc"
mount -t sysfs sysfs "${ROOTFS_DIR}/sys"
mount -o bind  /dev  "${ROOTFS_DIR}/dev"
mount -t devpts devpts "${ROOTFS_DIR}/dev/pts"

# Ensure cleanup on exit
cleanup_mounts() {
    umount -lf "${ROOTFS_DIR}/dev/pts" 2>/dev/null || true
    umount -lf "${ROOTFS_DIR}/dev"     2>/dev/null || true
    umount -lf "${ROOTFS_DIR}/sys"     2>/dev/null || true
    umount -lf "${ROOTFS_DIR}/proc"    2>/dev/null || true
}
trap cleanup_mounts EXIT

chroot "${ROOTFS_DIR}" /bin/bash << 'CHROOT_SCRIPT'
set -e
export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8

# Update
apt-get update -qq

# Core system
apt-get install -y --no-install-recommends \
    systemd systemd-sysv dbus \
    udev \
    util-linux \
    e2fsprogs \
    kmod \
    iproute2 \
    iputils-ping \
    nftables \
    openssh-server \
    openssl \
    ca-certificates \
    curl \
    wget \
    vim-tiny \
    nano \
    htop \
    tmux \
    sudo \
    cron \
    logrotate \
    tzdata \
    locales \
    less

# Networking tools
apt-get install -y --no-install-recommends \
    net-tools \
    ifupdown \
    dhcpcd5 \
    iw \
    wireless-tools \
    ntp \
    ntpdate

# Dev/runtime libraries needed by Mujina
apt-get install -y --no-install-recommends \
    libc6 \
    libssl3 \
    libgcc-s1 \
    libstdc++6

# Hardware interaction tools
apt-get install -y --no-install-recommends \
    i2c-tools \
    spi-tools \
    libgpiod2 \
    gpiod \
    minicom \
    picocom \
    screen

# libgpiod runtime (used by hb-manager Rust binary via gpio-cdev)
apt-get install -y --no-install-recommends \
    libgpiod2 \
    i2c-tools

# Cleanup
apt-get autoremove -y
apt-get clean
rm -rf /var/lib/apt/lists/*

# Set root password (change on first boot!)
echo "root:bcb100admin" | chpasswd
echo "WARNING: Default root password is bcb100admin – change it immediately!"

# Set timezone
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo "UTC" > /etc/timezone

# Generate locale
echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen
locale-gen

# Enable SSH root login for initial setup
sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/#PasswordAuthentication yes/PasswordAuthentication yes/' /etc/ssh/sshd_config

# Enable services
systemctl enable ssh
systemctl enable networking
systemctl enable ntp
systemctl enable cron

CHROOT_SCRIPT

log "Packages installed in chroot."

# ---------------------------------------------------------------------------
# 6. Install kernel modules into rootfs
# ---------------------------------------------------------------------------
MODULES_SRC="${OUTPUT_DIR}/modules"
if [[ -d "${MODULES_SRC}" ]]; then
    log "Installing kernel modules into rootfs..."
    cp -r "${MODULES_SRC}/lib/modules" "${ROOTFS_DIR}/lib/"
    log "Modules installed."
else
    warn "Kernel modules not found at ${MODULES_SRC}. Run 04_build_kernel.sh first."
fi

# ---------------------------------------------------------------------------
# 7. Copy Mujina binary (if already built)
# ---------------------------------------------------------------------------
MUJINA_BIN="${OUTPUT_DIR}/minerd"
if [[ -f "${MUJINA_BIN}" ]]; then
    log "Installing Mujina binary..."
    install -Dm755 "${MUJINA_BIN}" "${ROOTFS_DIR}/usr/bin/minerd"
fi

MUJINA_CLI="${OUTPUT_DIR}/minercli"
if [[ -f "${MUJINA_CLI}" ]]; then
    install -Dm755 "${MUJINA_CLI}" "${ROOTFS_DIR}/usr/bin/minercli"
fi

# ---------------------------------------------------------------------------
# 8. Install systemd service for Mujina
# ---------------------------------------------------------------------------
log "Installing Mujina systemd service..."
mkdir -p "${ROOTFS_DIR}/etc/mujina"
mkdir -p "${ROOTFS_DIR}/etc/systemd/system"

cat > "${ROOTFS_DIR}/etc/systemd/system/mujina-miner.service" << 'SVCEOF'
[Unit]
Description=Mujina Bitcoin Mining Daemon
After=network.target network-online.target
Wants=network-online.target
Documentation=https://mujina.org

[Service]
Type=notify
User=root
ExecStart=/usr/bin/minerd --config /etc/mujina/miner.toml
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=mujina-miner
LimitNOFILE=131072
LimitNPROC=4096
LimitSTACK=67108864

[Install]
WantedBy=multi-user.target
SVCEOF

# Enable service (creates symlink; binary may not be there yet)
chroot "${ROOTFS_DIR}" systemctl enable mujina-miner.service 2>/dev/null || true

# ---------------------------------------------------------------------------
# 9. Mujina default config
# ---------------------------------------------------------------------------
cat > "${ROOTFS_DIR}/etc/mujina/miner.toml" << 'TOMLEOF'
# ============================================================
# Mujina Miner Configuration - BCB100 Custom OS
# Hardware: STM32MP157C  |  256MB DDR  |  4GB eMMC
# 4x Hashboard connectors (HB0-HB3): Serial + Detect GPIO + Reset GPIO
# ============================================================
# Docs: https://github.com/256foundation/mujina

[pool]
# Stratum v1 pool URL (replace with your pool)
url      = "stratum+tcp://pool.braiins.com:3333"
user     = "YOUR_WALLET_ADDRESS.bcb100_worker"
password = "x"

# Stratum v2 (uncomment to use SRI proxy)
# url = "stratum2+tcp://v2.stratum.braiins.com"
# authority_public_key = "..."

[miner]
# BCB100 has 4 hashboard connector slots (HB0-HB3).
# Mujina auto-detects the ASIC type on each board and spawns a dedicated
# miner instance per slot. No driver assignment needed.
# Stable symlinks via udev (99-bcb100-hashboards.rules):
#   /dev/hb0 → ttySTM1 (USART3) — HB0 / CON7A
#   /dev/hb1 → ttySTM2 (UART5)  — HB1 / CON7B
#   /dev/hb2 → ttySTM3 (UART7)  — HB2 / CON7C
#   /dev/hb3 → ttySTM4 (UART8)  — HB3 / CON7D

[[boards]]
port = "/dev/hb0"
baud = 115200

[[boards]]
port = "/dev/hb1"
baud = 115200

[[boards]]
port = "/dev/hb2"
baud = 115200

[[boards]]
port = "/dev/hb3"
baud = 115200

[api]
# Mujina HTTP REST API
bind   = "0.0.0.0:4028"
enable = true

# Hashboard manager sidecar (detect/reset GPIO daemon)
# hb-manager runs on port 8082; Mujina queries it for slot state
hb_manager_url = "http://localhost:8082"

# PSU controller sidecar (Bitmain I2C protocol)
psu_url = "http://localhost:8081"

[logging]
level = "info"
file  = "/var/log/mujina/miner.log"
TOMLEOF

mkdir -p "${ROOTFS_DIR}/var/log/mujina"

# ---------------------------------------------------------------------------
# 10. Install Hashboard Manager (detect + reset GPIO per slot)
# ---------------------------------------------------------------------------
log "Installing Rust daemon configs and systemd units..."
SCRIPT_PARENT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HB_CONFIGS="${SCRIPT_PARENT}/configs/mujina"

# Note: hb-manager and psu-ctrl ARM binaries are cross-compiled in
# 06_build_mujina.sh (normal user, ARM toolchain already configured there)
# and installed into rootfs during 07_assemble_image.sh from OUTPUT_DIR.

# hardware.toml — GPIO pin map for all 4 hashboard slots
if [[ -f "${HB_CONFIGS}/hardware.toml" ]]; then
    install -Dm644 "${HB_CONFIGS}/hardware.toml" "${ROOTFS_DIR}/etc/mujina/hardware.toml"
    log "  hardware.toml installed"
fi

# hb-manager systemd unit
if [[ -f "${HB_CONFIGS}/hb_manager.service" ]]; then
    install -Dm644 "${HB_CONFIGS}/hb_manager.service" \
        "${ROOTFS_DIR}/etc/systemd/system/hb-manager.service"
    chroot "${ROOTFS_DIR}" systemctl enable hb-manager.service 2>/dev/null || true
    log "  hb-manager.service enabled"
fi

# psu-ctrl systemd unit
if [[ -f "${HB_CONFIGS}/psu.service" ]]; then
    install -Dm644 "${HB_CONFIGS}/psu.service" \
        "${ROOTFS_DIR}/etc/systemd/system/psu-ctrl.service"
    chroot "${ROOTFS_DIR}" systemctl enable psu-ctrl.service 2>/dev/null || true
    log "  psu-ctrl.service enabled"
fi

# udev rules: stable /dev/hbN symlinks for all 4 hashboard UART ports
# BCB100 (ii1-am2): ttySTM0=console, ttySTM1-4=hashboards HB0-HB3
mkdir -p "${ROOTFS_DIR}/etc/udev/rules.d"
cat > "${ROOTFS_DIR}/etc/udev/rules.d/99-bcb100-hashboards.rules" << 'UDEVRULES'
# BCB100 Hashboard Serial Port Symlinks (4 slots)
SUBSYSTEM=="tty", KERNEL=="ttySTM1", SYMLINK+="hb0", MODE="0660"
SUBSYSTEM=="tty", KERNEL=="ttySTM2", SYMLINK+="hb1", MODE="0660"
SUBSYSTEM=="tty", KERNEL=="ttySTM3", SYMLINK+="hb2", MODE="0660"
SUBSYSTEM=="tty", KERNEL=="ttySTM4", SYMLINK+="hb3", MODE="0660"
UDEVRULES
log "  udev rules for /dev/hb0-hb3 installed"

# ---------------------------------------------------------------------------
# 11. Cleanup QEMU binary (not needed on target)
# ---------------------------------------------------------------------------
rm -f "${ROOTFS_DIR}/usr/bin/qemu-arm-static"
cleanup_mounts

log "Root filesystem built at ${ROOTFS_DIR}"
du -sh "${ROOTFS_DIR}"

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Root filesystem ready!${NC}"
echo -e "${GREEN} Next step:  ./06_build_mujina.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
