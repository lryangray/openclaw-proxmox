#!/usr/bin/env bash
set -euo pipefail

#===============================================================================
# install-openclaw.sh
# Automated OpenClaw deployment on Proxmox 9 via Debian 12 LXC
#
# Run this script directly on your Proxmox host:
#   bash install-openclaw.sh
#
# What it does:
#   1. Creates an unprivileged Debian 12 LXC container
#   2. Installs OpenClaw (AI agent) + LiteLLM (Azure AI Foundry proxy)
#   3. Configures GitHub Copilot, Azure AI Foundry, and Telegram bot
#   4. Runs a full validation gauntlet to ensure everything works
#
# Requirements:
#   - Proxmox VE 9.x
#   - Internet access
#   - GitHub Copilot Enterprise subscription
#   - Azure AI Foundry endpoint + API key
#   - Telegram bot token (created via @BotFather)
#===============================================================================

#---------------------------------------
# Configuration
#---------------------------------------
LXC_CORES=2
LXC_MEMORY=2048        # MB
LXC_SWAP=512           # MB
LXC_DISK_GB=20
LXC_STORAGE="local-zfs"
LXC_BRIDGE="vmbr0"
LXC_HOSTNAME="openclaw"
LITELLM_PORT=4000
LITELLM_MASTER_KEY=""   # Generated during install

#---------------------------------------
# Colors and output helpers
#---------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

#---------------------------------------
# Runtime state
#---------------------------------------
CTID=""
CLEANUP_NEEDED=false
TEMPLATE_NAME=""
LXC_IP=""
TELEGRAM_TOKEN=""
BOT_USERNAME=""
AZURE_CONFIGURED=false

info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fatal() { err "$*"; cleanup; exit 1; }

step() {
    echo ""
    echo -e "${BOLD}━━━ $* ━━━${NC}"
}

#---------------------------------------
# Cleanup on failure
#---------------------------------------
cleanup() {
    if [[ "$CLEANUP_NEEDED" == true && -n "$CTID" ]]; then
        warn "Cleaning up failed LXC container $CTID..."
        pct stop "$CTID" 2>/dev/null || true
        pct destroy "$CTID" --purge 2>/dev/null || true
        warn "Container $CTID destroyed."
    fi
}
trap cleanup EXIT

#---------------------------------------
# Run command inside LXC
#---------------------------------------
lxc_exec() {
    pct exec "$CTID" -- bash -c "$1"
}

lxc_exec_interactive() {
    pct exec "$CTID" -- "$@"
}

#---------------------------------------
# Phase 1: Preflight Checks
#---------------------------------------
phase_preflight() {
    step "Phase 1: Preflight Checks"

    # Must be root
    if [[ $EUID -ne 0 ]]; then
        fatal "This script must be run as root on the Proxmox host."
    fi

    # Verify Proxmox
    if ! command -v pveversion &>/dev/null; then
        fatal "pveversion not found. Are you running this on a Proxmox host?"
    fi

    local pve_version
    pve_version=$(pveversion --verbose | head -1)
    info "Detected: $pve_version"

    if ! pveversion | grep -qE 'pve-manager/9\.'; then
        fatal "This script requires Proxmox VE 9.x. Detected: $pve_version"
    fi
    ok "Proxmox 9 confirmed."

    # Verify required commands
    for cmd in pct pveam pvesh curl; do
        if ! command -v "$cmd" &>/dev/null; then
            fatal "Required command '$cmd' not found."
        fi
    done
    ok "All required commands available."

    # Check available storage
    local avail_gb
    avail_gb=$(pvesm status | awk -v store="$LXC_STORAGE" '$1 == store {printf "%.0f", $5/1024/1024}')
    if [[ -z "$avail_gb" ]]; then
        fatal "Storage '$LXC_STORAGE' not found. Available storage:"
        pvesm status
    fi
    if (( avail_gb < LXC_DISK_GB + 5 )); then
        fatal "Not enough space on '$LXC_STORAGE'. Need ${LXC_DISK_GB}GB, have ${avail_gb}GB."
    fi
    ok "Storage '$LXC_STORAGE' has ${avail_gb}GB available."

    # Check available RAM
    local avail_mem_mb
    avail_mem_mb=$(awk '/MemAvailable/ {printf "%.0f", $2/1024}' /proc/meminfo)
    if (( avail_mem_mb < LXC_MEMORY )); then
        warn "Available RAM (${avail_mem_mb}MB) is less than LXC allocation (${LXC_MEMORY}MB)."
        warn "The container may not start if the host is under memory pressure."
    else
        ok "Available RAM: ${avail_mem_mb}MB (need ${LXC_MEMORY}MB)."
    fi

    # Download Debian 12 template if not present
    info "Checking for Debian 12 template..."
    pveam update >/dev/null 2>&1 || warn "pveam update failed — using cached template list."

    local template_name
    template_name=$(pveam available --section system | awk '/debian-12-standard/ {print $2}' | sort -V | tail -1)
    if [[ -z "$template_name" ]]; then
        fatal "No Debian 12 template found in pveam repository."
    fi
    info "Latest template: $template_name"

    # Check if already downloaded
    if pveam list local | grep -q "$template_name"; then
        ok "Template already downloaded."
    else
        info "Downloading $template_name ..."
        if ! pveam download local "$template_name"; then
            fatal "Failed to download template."
        fi
        ok "Template downloaded."
    fi

    # Store for later phases
    TEMPLATE_NAME="$template_name"
}
