#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 1: WSL Environment Setup
# =============================================================================
# Installs all host-side build dependencies inside WSL (Ubuntu 22.04+).
# Run this ONCE as a normal user (sudo will be called where needed).
#
# Usage:
#   chmod +x 01_wsl_setup.sh
#   ./01_wsl_setup.sh
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

# ---------------------------------------------------------------------------
# 0. Sanity checks
# ---------------------------------------------------------------------------
[[ "$(id -u)" -eq 0 ]] && die "Do NOT run this script as root. Use a regular user."
grep -qi microsoft /proc/version 2>/dev/null || warn "Not detected as WSL – continuing anyway."

UBUNTU_VER=$(lsb_release -rs 2>/dev/null || echo "0")
info "Ubuntu version: ${UBUNTU_VER}"
[[ "${UBUNTU_VER}" == "22.04" || "${UBUNTU_VER}" == "24.04" ]] \
    || warn "Tested on 22.04 / 24.04. Proceed with caution on ${UBUNTU_VER}."

# ---------------------------------------------------------------------------
# 1. Core build tools
# ---------------------------------------------------------------------------
log "Updating apt and installing core build tools..."
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
    build-essential gcc g++ make cmake ninja-build \
    bison flex gawk bc cpio rsync \
    git curl wget unzip xz-utils file \
    python3 python3-dev \
    libssl-dev libelf-dev libncurses-dev \
    pkg-config autoconf automake libtool \
    device-tree-compiler \
    swig \
    u-boot-tools \
    dosfstools mtools parted \
    fdisk gdisk \
    qemu-user-static binfmt-support \
    debootstrap \
    lzop zstd \
    libgmp-dev libmpfr-dev libmpc-dev \
    texinfo

log "Core tools installed."

# ---------------------------------------------------------------------------
# 2. ARM cross-compiler toolchain
# ---------------------------------------------------------------------------
log "Installing ARM cross-compilation toolchain..."
sudo apt-get install -y --no-install-recommends \
    gcc-arm-linux-gnueabihf \
    g++-arm-linux-gnueabihf \
    binutils-arm-linux-gnueabihf \
    cpp-arm-linux-gnueabihf

ARM_GCC=$(which arm-linux-gnueabihf-gcc)
log "ARM GCC: ${ARM_GCC} -> $(${ARM_GCC} --version | head -1)"

# ---------------------------------------------------------------------------
# 3. Rust toolchain (for Mujina)
# ---------------------------------------------------------------------------
log "Installing Rust toolchain..."
if ! command -v rustup &>/dev/null; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --default-toolchain stable
fi
source "${HOME}/.cargo/env"
rustup update stable
rustup target add armv7-unknown-linux-gnueabihf
log "Rust $(rustc --version) installed with ARMv7 target."

# ---------------------------------------------------------------------------
# 4. Nix package manager (used by bos-build)
# ---------------------------------------------------------------------------
log "Installing Nix..."
if ! command -v nix &>/dev/null; then
    curl --proto '=https' --tlsv1.2 -sSfL \
        https://install.determinate.systems/nix | sh -s -- install \
        --extra-conf "sandbox = false" \
        --no-confirm
    # shellcheck source=/dev/null
    source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
else
    info "Nix already installed: $(nix --version)"
fi

# ---------------------------------------------------------------------------
# 5. Build and install stm32image (Rust — wraps raw binaries into .stm32 format)
# ---------------------------------------------------------------------------
log "Building Rust host tools (stm32image, hb-manager, psu-ctrl)..."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_ROOT="${SCRIPT_DIR}/../tools"
source "${HOME}/.cargo/env" 2>/dev/null || true
mkdir -p "${HOME}/.local/bin"

for TOOL in stm32image hb-manager psu-ctrl; do
    TOOL_DIR="${TOOLS_ROOT}/${TOOL}"
    if [[ -d "${TOOL_DIR}" ]]; then
        log "  Building ${TOOL}..."
        cargo build --release --manifest-path "${TOOL_DIR}/Cargo.toml"
        BINARY_NAME="${TOOL}"
        install -Dm755 "${TOOL_DIR}/target/release/${BINARY_NAME}" "${HOME}/.local/bin/${BINARY_NAME}"
        log "  ${TOOL} → ~/.local/bin/${TOOL}"
    else
        warn "  tools/${TOOL} not found — skipping."
    fi
done

# ---------------------------------------------------------------------------
# 6. WSL-specific tweaks
# ---------------------------------------------------------------------------
if grep -qi microsoft /proc/version 2>/dev/null; then
    log "Applying WSL-specific tweaks..."

    # Increase max user watches (needed for large kernel builds)
    echo "fs.inotify.max_user_watches=524288" \
        | sudo tee /etc/sysctl.d/60-inotify.conf > /dev/null
    sudo sysctl --system -q

    # Symlink /dev/null workaround for some OpenWRT scripts
    if [[ ! -e /dev/null ]]; then
        warn "/dev/null missing - attempting fix..."
        sudo mknod -m 666 /dev/null c 1 3
    fi
fi

# ---------------------------------------------------------------------------
# 7. Environment variables file
# ---------------------------------------------------------------------------
ENV_FILE="${HOME}/.bcb100_env"
log "Writing environment file to ${ENV_FILE}..."
cat > "${ENV_FILE}" << 'ENVEOF'
# BCB100 Build Environment
export CROSS_COMPILE=arm-linux-gnueabihf-
export ARCH=arm
export BCB100_BUILD_DIR="${HOME}/bcb100-build"
export MUJINA_DIR="${BCB100_BUILD_DIR}/mujina"
export BOS_BUILD_DIR="${BCB100_BUILD_DIR}/bos-build"
export OPENWRT_DIR="${BCB100_BUILD_DIR}/openwrt"
export LINUX_DIR="${BCB100_BUILD_DIR}/linux-stm"
export UBOOT_DIR="${BCB100_BUILD_DIR}/u-boot-stm"
export OUTPUT_DIR="${BCB100_BUILD_DIR}/output"
export PATH="${HOME}/.local/bin:${HOME}/.cargo/bin:${PATH}"
# Parallel jobs (set to nproc-1 to keep system responsive)
export NPROC=$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))
ENVEOF

# Source it now and add to .bashrc
# shellcheck source=/dev/null
source "${ENV_FILE}"
grep -q "bcb100_env" "${HOME}/.bashrc" 2>/dev/null \
    || echo "source \${HOME}/.bcb100_env" >> "${HOME}/.bashrc"

# ---------------------------------------------------------------------------
# 8. Verify critical tools
# ---------------------------------------------------------------------------
log "Verifying tool chain..."
TOOLS=(
    "arm-linux-gnueabihf-gcc"
    "arm-linux-gnueabihf-ld"
    "dtc"
    "rustc"
    "cargo"
    "stm32image"
    "hb-manager"
    "psu-ctrl"
    "git"
    "mkimage"
)
ALL_OK=true
for t in "${TOOLS[@]}"; do
    if command -v "${t}" &>/dev/null; then
        echo -e "  ${GREEN}✓${NC} ${t}"
    else
        echo -e "  ${RED}✗${NC} ${t} (MISSING)"
        ALL_OK=false
    fi
done

if ${ALL_OK}; then
    log "All tools present. Environment setup complete!"
else
    die "Some tools are missing. Check apt errors above."
fi

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} WSL environment is ready!${NC}"
echo -e "${GREEN} Next step:  ./02_clone_repos.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
