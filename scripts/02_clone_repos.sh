#!/usr/bin/env bash
# =============================================================================
# BCB100 Custom OS - Step 2: Clone All Repositories
# =============================================================================
# Clones all required repos from GitHub into ~/bcb100-build/
#
# Usage:
#   source ~/.bcb100_env
#   ./02_clone_repos.sh
# =============================================================================

set -euo pipefail

GREEN='\033[0;32m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

# Load env if not already sourced
[[ -z "${BCB100_BUILD_DIR:-}" ]] && source "${HOME}/.bcb100_env"

# ---------------------------------------------------------------------------
# Repository definitions
# ---------------------------------------------------------------------------
declare -A REPOS=(
    ["bos-build"]="https://github.com/braiins/bos-build.git"
    ["BCB100"]="https://github.com/braiins/BCB100.git"
    ["bos-assets"]="https://github.com/braiins/bos-assets.git"
    ["u-boot-stm"]="https://github.com/braiins/u-boot-stm.git"
    ["openwrt"]="https://github.com/braiins/openwrt.git"
    ["linux-stm"]="https://github.com/braiins/linux-stm.git"
    ["mujina"]="https://github.com/256foundation/mujina.git"
)

# Map local folder names to env vars
declare -A REPO_DIRS=(
    ["bos-build"]="${BOS_BUILD_DIR}"
    ["BCB100"]="${BCB100_BUILD_DIR}/BCB100"
    ["bos-assets"]="${BCB100_BUILD_DIR}/bos-assets"
    ["u-boot-stm"]="${UBOOT_DIR}"
    ["openwrt"]="${OPENWRT_DIR}"
    ["linux-stm"]="${LINUX_DIR}"
    ["mujina"]="${MUJINA_DIR}"
)

# Shallow clone depth (speeds up clone significantly)
DEPTH=1

# ---------------------------------------------------------------------------
# Create base directory
# ---------------------------------------------------------------------------
mkdir -p "${BCB100_BUILD_DIR}"
mkdir -p "${OUTPUT_DIR}"
log "Build directory: ${BCB100_BUILD_DIR}"

# ---------------------------------------------------------------------------
# Clone or update each repo
# ---------------------------------------------------------------------------
for name in "${!REPOS[@]}"; do
    url="${REPOS[$name]}"
    dir="${REPO_DIRS[$name]}"

    if [[ -d "${dir}/.git" ]]; then
        info "Already cloned: ${name} → updating..."
        git -C "${dir}" fetch --depth="${DEPTH}" origin
        git -C "${dir}" reset --hard origin/HEAD
    else
        log "Cloning ${name}..."
        git clone --depth="${DEPTH}" "${url}" "${dir}"
    fi
    echo -e "  ${GREEN}✓${NC} ${name} → ${dir}"
done

# ---------------------------------------------------------------------------
# Link BCB100 board configs into bos-build (if needed)
# ---------------------------------------------------------------------------
log "Linking BCB100 config into bos-build..."
BCB100_CONFIG_SRC="${BCB100_BUILD_DIR}/BCB100"
BCB100_CONFIG_DST="${BOS_BUILD_DIR}/board/bcb100"
if [[ -d "${BCB100_CONFIG_SRC}" && -d "${BOS_BUILD_DIR}" ]]; then
    mkdir -p "${BOS_BUILD_DIR}/board"
    ln -sfn "${BCB100_CONFIG_SRC}" "${BCB100_CONFIG_DST}" \
        && echo -e "  ${GREEN}✓${NC} BCB100 config linked" \
        || info "BCB100 link already exists or failed (check manually)"
fi

# ---------------------------------------------------------------------------
# Show summary
# ---------------------------------------------------------------------------
echo ""
log "Repository clone complete. Directory layout:"
tree -L 2 "${BCB100_BUILD_DIR}" 2>/dev/null || ls -la "${BCB100_BUILD_DIR}"

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} Repos ready!${NC}"
echo -e "${GREEN} Next step:  ./03_build_bootloader.sh${NC}"
echo -e "${GREEN}============================================================${NC}"
