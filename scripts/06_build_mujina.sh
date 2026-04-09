#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 6: Cross-compile Mujina Miner for ARMv7
# =============================================================================
# Builds the Mujina Bitcoin mining firmware for armhf (BCB100 STM32MP157).
#
# Mujina is a Rust async application using Tokio.
# We use cross-rs for reproducible cross-compilation.
#
# Usage:
#   source ~/.bcb100_env
#   ./06_build_mujina.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env"

MUJINA_DIR="${MUJINA_DIR:-${BCB100_BUILD_DIR}/mujina}"
OUTPUT_DIR="${OUTPUT_DIR:-${BCB100_BUILD_DIR}/output}"
TARGET="armv7-unknown-linux-gnueabihf"

[[ -d "${MUJINA_DIR}/.git" ]] || die "Mujina repo not found. Run 02_clone_repos.sh first."

# ---------------------------------------------------------------------------
# 1. Ensure Rust + ARMv7 target
# ---------------------------------------------------------------------------
log "Checking Rust toolchain..."
source "${HOME}/.cargo/env" 2>/dev/null || true
command -v rustc &>/dev/null || die "Rust not installed. Run 01_wsl_setup.sh first."
rustup target add "${TARGET}"
info "Rust: $(rustc --version)"
info "Target: ${TARGET}"

# ---------------------------------------------------------------------------
# 2. Install cross-rs (Docker-based cross compiler – easier than manual sysroot)
# ---------------------------------------------------------------------------
# Method A: cross-rs (preferred if Docker is available)
# Method B: direct cargo with system ARM gcc toolchain

USE_CROSS=false
if command -v docker &>/dev/null && docker info &>/dev/null 2>&1; then
    log "Docker detected – using cross-rs for cross-compilation."
    cargo install cross --git https://github.com/cross-rs/cross 2>/dev/null \
        || cargo install cross
    USE_CROSS=true
else
    info "Docker not available – using direct cargo + ARM gcc toolchain."
    # Set linker for cross-compilation
    mkdir -p "${HOME}/.cargo"
    if ! grep -q "armv7-unknown-linux-gnueabihf" "${HOME}/.cargo/config.toml" 2>/dev/null; then
        cat >> "${HOME}/.cargo/config.toml" << 'CARGOCONF'

[target.armv7-unknown-linux-gnueabihf]
linker = "arm-linux-gnueabihf-gcc"
ar     = "arm-linux-gnueabihf-ar"
CARGOCONF
        info "Added ARM linker config to ~/.cargo/config.toml"
    fi
fi

# ---------------------------------------------------------------------------
# 3. Build Mujina
# ---------------------------------------------------------------------------
log "Building Mujina for ${TARGET}..."
cd "${MUJINA_DIR}"

# Check workspace structure
if [[ -f "Cargo.toml" ]]; then
    info "Cargo workspace found."
    cat Cargo.toml | grep -E "^\[|^name|^members" | head -20
fi

BUILD_FLAGS=(
    --release
    --target "${TARGET}"
)

# Identify the binary crates
BINARY_TARGETS=()
while IFS= read -r line; do
    [[ "${line}" == *"name ="* ]] && BIN="${line##*= }" && BIN="${BIN//\"/}" && BIN="${BIN// /}" \
        && BINARY_TARGETS+=("${BIN}")
done < <(grep -r "^\[\[bin\]\]" -A2 "${MUJINA_DIR}" 2>/dev/null | grep "name =")

if [[ ${#BINARY_TARGETS[@]} -gt 0 ]]; then
    info "Found binary targets: ${BINARY_TARGETS[*]}"
    for bin in "${BINARY_TARGETS[@]}"; do
        BUILD_FLAGS+=(--bin "${bin}")
    done
fi

# OpenSSL cross-compilation environment
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_PATH="/usr/lib/arm-linux-gnueabihf/pkgconfig:${PKG_CONFIG_PATH:-}"
export OPENSSL_DIR="/usr/lib/arm-linux-gnueabihf"
export OPENSSL_LIB_DIR="/usr/lib/arm-linux-gnueabihf"
export OPENSSL_INCLUDE_DIR="/usr/include"
export OPENSSL_STATIC=0
export CC_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-gcc"
export CXX_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-g++"
export AR_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-ar"

if ${USE_CROSS}; then
    cross build "${BUILD_FLAGS[@]}"
else
    cargo build "${BUILD_FLAGS[@]}"
fi

# ---------------------------------------------------------------------------
# 4. Copy Mujina binaries to output
# ---------------------------------------------------------------------------
log "Copying Mujina binaries to ${OUTPUT_DIR}..."
RELEASE_DIR="${MUJINA_DIR}/target/${TARGET}/release"

for binary in minerd minercli mujina miner; do
    if [[ -f "${RELEASE_DIR}/${binary}" ]]; then
        cp -v "${RELEASE_DIR}/${binary}" "${OUTPUT_DIR}/"
        log "  Copied: ${binary} ($(du -h "${RELEASE_DIR}/${binary}" | cut -f1))"
    fi
done

# Also copy any found executables (filter out .d .rlib)
find "${RELEASE_DIR}" -maxdepth 1 -type f -executable \
    ! -name "*.d" ! -name "*.rlib" ! -name "*.so" \
    -exec cp -v {} "${OUTPUT_DIR}/" \;

# ---------------------------------------------------------------------------
# 4b. Cross-compile BCB100 Rust daemons (hb-manager, psu-ctrl, stm32image)
# ---------------------------------------------------------------------------
log "Cross-compiling BCB100 Rust tools for ${TARGET}..."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_ROOT="${SCRIPT_DIR}/../tools"

# Ensure ARM linker config is present (same config used for Mujina above)
mkdir -p "${HOME}/.cargo"
if ! grep -q "armv7-unknown-linux-gnueabihf" "${HOME}/.cargo/config.toml" 2>/dev/null; then
    cat >> "${HOME}/.cargo/config.toml" << 'CARGOCONF'

[target.armv7-unknown-linux-gnueabihf]
linker = "arm-linux-gnueabihf-gcc"
ar     = "arm-linux-gnueabihf-ar"
CARGOCONF
fi

export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_PATH="/usr/lib/arm-linux-gnueabihf/pkgconfig:${PKG_CONFIG_PATH:-}"
export CC_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-gcc"
export CXX_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-g++"
export AR_armv7_unknown_linux_gnueabihf="arm-linux-gnueabihf-ar"

for TOOL in hb-manager psu-ctrl; do
    TOOL_DIR="${TOOLS_ROOT}/${TOOL}"
    if [[ ! -d "${TOOL_DIR}" ]]; then
        warn "  tools/${TOOL} not found — skipping."
        continue
    fi
    log "  Building ${TOOL} for ${TARGET}..."
    cargo build --release \
        --manifest-path "${TOOL_DIR}/Cargo.toml" \
        --target "${TARGET}"
    BIN="${TOOL_DIR}/target/${TARGET}/release/${TOOL}"
    if [[ -f "${BIN}" ]]; then
        cp -v "${BIN}" "${OUTPUT_DIR}/"
        log "  ${TOOL} → ${OUTPUT_DIR}/ ($(du -h "${BIN}" | cut -f1))"
    else
        warn "  ${TOOL} binary not found after build"
    fi
done

# stm32image is a host tool (x86) — build native, not ARM
STMI_DIR="${TOOLS_ROOT}/stm32image"
if [[ -d "${STMI_DIR}" ]]; then
    log "  Building stm32image (host/native)..."
    cargo build --release --manifest-path "${STMI_DIR}/Cargo.toml"
    install -Dm755 "${STMI_DIR}/target/release/stm32image" "${HOME}/.local/bin/stm32image"
    log "  stm32image → ~/.local/bin/"
fi

# ---------------------------------------------------------------------------
# 5. Verify all ARM binaries
# ---------------------------------------------------------------------------
log "Verifying ARM binaries in ${OUTPUT_DIR}:"
ALL_BINS=(minerd minercli hb-manager psu-ctrl)
for bin in "${ALL_BINS[@]}"; do
    f="${OUTPUT_DIR}/${bin}"
    if [[ -f "${f}" ]]; then
        ARCH_INFO=$(file "${f}")
        if echo "${ARCH_INFO}" | grep -q "ARM"; then
            echo -e "  ${GREEN}✓${NC} ${bin} — ARM ($(du -h "${f}" | cut -f1))"
        else
            echo -e "  ${RED}✗${NC} ${bin} — NOT ARM: ${ARCH_INFO}"
        fi
    else
        echo -e "  ${YELLOW}?${NC} ${bin} — not found"
    fi
done

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Mujina cross-compilation done!${NC}"
echo -e "${GREEN} Next step:  ./07_assemble_image.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
