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
AZURE_FIRST_MODEL=""

info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fatal() { err "$*"; exit 1; }

step() {
    echo ""
    echo -e "${BOLD}━━━ $* ━━━${NC}"
}

#---------------------------------------
# Cleanup on failure
#---------------------------------------
cleanup() {
    if [[ "$CLEANUP_NEEDED" == true && -n "$CTID" ]]; then
        CLEANUP_NEEDED=false  # guard against double-execution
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
    # Pass command via heredoc to avoid double-quote escaping issues with bash -c
    pct exec "$CTID" -- bash -s <<< "$1"
}

lxc_exec_interactive() {
    pct exec "$CTID" -- "$@"
}

lxc_push_file() {
    local dest="$1"
    local content="$2"
    local mode="${3:-644}"
    local tmpfile
    tmpfile=$(mktemp)
    printf '%s' "$content" > "$tmpfile"
    pct push "$CTID" "$tmpfile" "$dest"
    rm -f "$tmpfile"
    if [[ "$mode" != "644" ]]; then
        lxc_exec "chmod $mode $dest"
    fi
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
    avail_gb=$(pvesm status | awk -v store="$LXC_STORAGE" '$1 == store {printf "%.0f", $6/1024/1024}')
    if [[ -z "$avail_gb" ]]; then
        pvesm status >&2
        fatal "Storage '$LXC_STORAGE' not found. Check available storage above."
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

#---------------------------------------
# Phase 2: Create LXC Container
#---------------------------------------
phase_create_lxc() {
    step "Phase 2: Create LXC Container"

    # Get next available CT ID
    info "Requesting next available CT ID..."
    CTID=$(pvesh get /cluster/nextid)
    # pvesh may return the ID with quotes or whitespace; strip them
    CTID="${CTID//\"/}"
    CTID="${CTID//[[:space:]]/}"
    if [[ -z "$CTID" || ! "$CTID" =~ ^[0-9]+$ ]]; then
        fatal "Failed to obtain a valid CT ID (got: '$CTID')."
    fi
    ok "Will use CT ID: $CTID"

    # Create unprivileged LXC container
    info "Creating unprivileged LXC container..."
    if ! pct create "$CTID" "local:vztmpl/$TEMPLATE_NAME" \
        --hostname "$LXC_HOSTNAME" \
        --ostype debian \
        --unprivileged 1 \
        --cores "$LXC_CORES" \
        --memory "$LXC_MEMORY" \
        --swap "$LXC_SWAP" \
        --rootfs "$LXC_STORAGE:$LXC_DISK_GB" \
        --net0 "name=eth0,bridge=$LXC_BRIDGE,ip=dhcp" \
        --features "nesting=1" \
        --onboot 1; then
        fatal "pct create failed."
    fi

    # pct create succeeded — from this point we need cleanup on failure
    CLEANUP_NEEDED=true
    ok "Container $CTID created."

    # Start the container
    info "Starting container $CTID..."
    if ! pct start "$CTID"; then
        fatal "Failed to start container $CTID."
    fi
    ok "Container $CTID started."

    # Wait for DHCP lease (poll hostname -I inside container)
    info "Waiting for DHCP lease (up to 60s)..."
    local ip="" retries=30
    for (( i=1; i<=retries; i++ )); do
        ip=$(lxc_exec "hostname -I 2>/dev/null" | awk '{print $1}') || true
        if [[ -n "$ip" && "$ip" != "127.0.0.1" ]]; then
            break
        fi
        ip=""
        sleep 2
    done
    if [[ -z "$ip" ]]; then
        fatal "Container did not obtain an IP address within 60 seconds."
    fi
    ok "Container IP: $ip"

    # Verify DNS resolution works inside container
    info "Verifying DNS resolution (up to 20s)..."
    local dns_ok=false dns_retries=10
    for (( i=1; i<=dns_retries; i++ )); do
        if lxc_exec "getent hosts deb.nodesource.com" &>/dev/null; then
            dns_ok=true
            break
        fi
        sleep 2
    done
    if [[ "$dns_ok" != true ]]; then
        fatal "DNS resolution failed inside container after 20 seconds."
    fi
    ok "DNS resolution working."

    # Store the IP for later phases
    LXC_IP="$ip"
    ok "Phase 2 complete — CT $CTID running at $LXC_IP"
}

#---------------------------------------
# Phase 3: Software Installation
#---------------------------------------
phase_install_software() {
    step "Phase 3: Software Installation"

    # --- Base dependencies ---
    info "Updating apt and installing base dependencies..."
    lxc_exec "DEBIAN_FRONTEND=noninteractive apt-get update -qq" \
        || fatal "apt-get update failed."
    lxc_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        curl gnupg git python3 python3-pip python3-venv ca-certificates" \
        || fatal "Failed to install base dependencies."
    ok "Base dependencies installed."

    # --- Node.js 24 via NodeSource ---
    info "Installing Node.js 24 from NodeSource..."

    # Download GPG key
    lxc_exec "curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        | gpg --dearmor -o /usr/share/keyrings/nodesource.gpg" \
        || fatal "Failed to download NodeSource GPG key."

    # Add repository
    lxc_exec "echo 'deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main' \
        > /etc/apt/sources.list.d/nodesource.list" \
        || fatal "Failed to add NodeSource repository."

    # Install nodejs
    lxc_exec "DEBIAN_FRONTEND=noninteractive apt-get update -qq" \
        || fatal "apt-get update failed after adding NodeSource repo."
    lxc_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs" \
        || fatal "Failed to install Node.js."

    # Verify Node.js version
    local node_version
    node_version=$(lxc_exec "node --version") || fatal "node --version failed."
    if [[ ! "$node_version" =~ ^v24\. ]]; then
        fatal "Expected Node.js v24.x but got: $node_version"
    fi
    ok "Node.js installed: $node_version"

    # --- OpenClaw ---
    info "Installing OpenClaw..."
    lxc_exec "npm install -g openclaw@latest" \
        || fatal "Failed to install OpenClaw."

    local openclaw_version
    openclaw_version=$(lxc_exec "openclaw --version") || fatal "openclaw --version failed."
    if [[ -z "$openclaw_version" ]]; then
        fatal "openclaw --version returned empty output."
    fi
    ok "OpenClaw installed: $openclaw_version"

    # --- LiteLLM in Python venv ---
    info "Installing LiteLLM in Python virtual environment..."

    lxc_exec "python3 -m venv /opt/litellm/venv" \
        || fatal "Failed to create Python venv at /opt/litellm/venv."

    lxc_exec "/opt/litellm/venv/bin/pip install 'litellm[proxy]'" \
        || fatal "Failed to install litellm[proxy]."

    local litellm_version
    litellm_version=$(lxc_exec "/opt/litellm/venv/bin/python -m litellm --version 2>/dev/null || /opt/litellm/venv/bin/pip show litellm | grep -i '^Version:' | awk '{print \$2}'") \
        || fatal "Failed to determine LiteLLM version."
    if [[ -z "$litellm_version" ]]; then
        fatal "LiteLLM version check returned empty output."
    fi
    ok "LiteLLM installed: $litellm_version"

    ok "Phase 3 complete — all software installed."
}

#---------------------------------------
# Phase 4: Interactive Configuration
#---------------------------------------
phase_configure() {
    step "Phase 4: Interactive Configuration"

    # ------------------------------------------
    # 4.1 Generate LiteLLM master key
    # ------------------------------------------
    info "Generating LiteLLM master key..."
    LITELLM_MASTER_KEY="sk-$(openssl rand -hex 16)"
    ok "LiteLLM master key generated."

    # ------------------------------------------
    # 4.2 GitHub Copilot Authentication
    # ------------------------------------------
    step "GitHub Copilot Authentication"
    echo ""
    echo -e "${BOLD}You will now authenticate with GitHub Copilot.${NC}"
    echo "This uses a device-login flow:"
    echo "  1. A URL and a one-time code will be displayed."
    echo "  2. Open the URL in your browser."
    echo "  3. Enter the code and authorize the application."
    echo "  4. Return here once complete."
    echo ""

    info "Running OpenClaw onboard (non-interactive)..."
    lxc_exec "openclaw onboard --install-daemon --non-interactive --flow manual" || true

    info "Starting GitHub Copilot interactive login..."
    echo ""
    lxc_exec_interactive openclaw models auth login-github-copilot \
        || fatal "GitHub Copilot login failed. Please re-run the installer to try again."

    info "Verifying Copilot authentication..."
    local models_output
    models_output=$(lxc_exec "openclaw models list 2>&1") || true
    if ! echo "$models_output" | grep -qi "copilot"; then
        fatal "GitHub Copilot authentication failed — 'copilot' not found in model list."
    fi
    ok "GitHub Copilot authenticated successfully."

    # ------------------------------------------
    # 4.3 Azure AI Foundry Configuration
    # ------------------------------------------
    step "Azure AI Foundry Configuration"
    echo ""
    echo -e "${BOLD}Configure Azure AI Foundry (optional).${NC}"
    echo "If you do not have an Azure AI Foundry endpoint, press Enter to skip."
    echo ""

    local azure_endpoint="" azure_api_key="" azure_models_csv=""

    read -rp "Azure AI Foundry endpoint URL (or blank to skip): " azure_endpoint

    if [[ -z "$azure_endpoint" ]]; then
        warn "No Azure endpoint provided — skipping Azure AI Foundry."
        warn "You can add Azure models later by editing the config files."
        AZURE_CONFIGURED=false
    else
        read -rsp "Azure AI Foundry API key: " azure_api_key
        echo ""
        if [[ -z "$azure_api_key" ]]; then
            fatal "Azure endpoint was provided but API key is empty."
        fi

        read -rp "Model deployment names (comma-separated, e.g. gpt-4o,gpt-4o-mini): " azure_models_csv
        if [[ -z "$azure_models_csv" ]]; then
            fatal "Azure endpoint was provided but model deployment names are empty."
        fi

        # Normalize: strip trailing slash from endpoint URL
        azure_endpoint="${azure_endpoint%/}"

        AZURE_CONFIGURED=true
        ok "Azure AI Foundry configured with endpoint: $azure_endpoint"
    fi

    # ------------------------------------------
    # 4.4 Telegram Bot Setup
    # ------------------------------------------
    step "Telegram Bot Setup"
    echo ""
    echo -e "${BOLD}Create a Telegram bot via @BotFather:${NC}"
    echo "  1. Open Telegram and search for @BotFather."
    echo "  2. Send /newbot and follow the prompts."
    echo "  3. Choose a name and username for your bot."
    echo "  4. BotFather will give you an HTTP API token."
    echo "  5. Copy the token and paste it below."
    echo ""

    local telegram_token=""
    read -rp "Telegram bot token: " telegram_token
    if [[ -z "$telegram_token" ]]; then
        fatal "Telegram bot token is required."
    fi

    info "Validating Telegram bot token..."
    local tg_response
    tg_response=$(curl -s "https://api.telegram.org/bot${telegram_token}/getMe") || fatal "Failed to reach Telegram API."

    if ! echo "$tg_response" | grep -q '"ok":true'; then
        fatal "Invalid Telegram bot token. API response: $tg_response"
    fi

    local bot_username
    bot_username=$(echo "$tg_response" | grep -o '"username":"[^"]*"' | head -1 | cut -d'"' -f4)
    if [[ -z "$bot_username" ]]; then
        fatal "Could not extract bot username from Telegram API response."
    fi

    TELEGRAM_TOKEN="$telegram_token"
    BOT_USERNAME="$bot_username"
    ok "Telegram bot validated: @${BOT_USERNAME}"

    # ------------------------------------------
    # 4.5 Write LiteLLM config file
    # ------------------------------------------
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        info "Writing LiteLLM config (/opt/litellm/litellm_config.yaml)..."

        # Build model_list YAML entries from comma-separated deployments
        local model_entries=""
        IFS=',' read -ra azure_models_arr <<< "$azure_models_csv"
        for deployment in "${azure_models_arr[@]}"; do
            deployment=$(echo "$deployment" | xargs)  # trim whitespace
            model_entries+="  - model_name: ${deployment}
    litellm_params:
      model: azure_ai/${deployment}
      api_key: os.environ/AZURE_AI_API_KEY
      api_base: os.environ/AZURE_AI_API_BASE
"
        done

        local litellm_yaml_content
        litellm_yaml_content=$(cat <<EOF
model_list:
${model_entries}
general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
EOF
)
        lxc_push_file "/opt/litellm/litellm_config.yaml" "$litellm_yaml_content"
        ok "LiteLLM config written."
    else
        info "Writing minimal LiteLLM config (Azure not configured)..."
        local litellm_yaml_content
        litellm_yaml_content=$(cat <<'EOF'
model_list: []

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
EOF
)
        lxc_push_file "/opt/litellm/litellm_config.yaml" "$litellm_yaml_content"
        ok "Minimal LiteLLM config written."
    fi

    # ------------------------------------------
    # 4.6 Write LiteLLM env file
    # ------------------------------------------
    info "Writing LiteLLM env file (/opt/litellm/.env)..."
    local env_content
    env_content=$(cat <<EOF
AZURE_AI_API_KEY=${azure_api_key}
AZURE_AI_API_BASE=${azure_endpoint}
LITELLM_MASTER_KEY=${LITELLM_MASTER_KEY}
EOF
)
    lxc_push_file "/opt/litellm/.env" "$env_content"
    lxc_exec "chmod 600 /opt/litellm/.env"
    ok "LiteLLM env file written."

    # ------------------------------------------
    # 4.7 Write OpenClaw config
    # ------------------------------------------
    info "Writing OpenClaw config (/root/.openclaw/openclaw.json)..."
    lxc_exec "mkdir -p /root/.openclaw"

    # Build fallbacks array and models allowlist
    local fallbacks_json=""
    local models_allowlist=""

    # Always include github-copilot/gpt-4o
    models_allowlist='"github-copilot/gpt-4o"'

    if [[ "$AZURE_CONFIGURED" == true ]]; then
        IFS=',' read -ra azure_models_arr <<< "$azure_models_csv"
        local first_azure_model
        first_azure_model=$(echo "${azure_models_arr[0]}" | xargs)
        AZURE_FIRST_MODEL="$first_azure_model"
        fallbacks_json="\"azure_ai/${first_azure_model}\", \"github-copilot/gpt-4o\""

        for deployment in "${azure_models_arr[@]}"; do
            deployment=$(echo "$deployment" | xargs)
            models_allowlist+=", \"azure_ai/${deployment}\""
        done
    else
        fallbacks_json='"github-copilot/gpt-4o"'
    fi

    local json_content
    json_content=$(cat <<EOF
{
  "models": {
    "providers": {
      "litellm": {
        "url": "http://127.0.0.1:${LITELLM_PORT}",
        "apiKey": "${LITELLM_MASTER_KEY}"
      }
    }
  },
  "agents": {
    "defaults": {
      "model": {
        "primary": "github-copilot/gpt-4o",
        "fallbacks": [${fallbacks_json}]
      },
      "models": [${models_allowlist}]
    }
  },
  "channels": {
    "telegram": {
      "botToken": "${telegram_token}",
      "dmPolicy": "pairing"
    }
  }
}
EOF
)
    lxc_push_file "/root/.openclaw/openclaw.json" "$json_content"
    lxc_exec "chmod 600 /root/.openclaw/openclaw.json"
    ok "OpenClaw config written."

    ok "Phase 4 complete — all services configured."
}

#---------------------------------------
# Phase 5: Systemd Service Setup
#---------------------------------------
phase_setup_services() {
    step "Phase 5: Service Setup"

    # ------------------------------------------
    # 5.1 Create LiteLLM systemd service
    # ------------------------------------------
    info "Creating LiteLLM systemd service..."
    local unit_content
    unit_content=$(cat <<EOF
[Unit]
Description=LiteLLM Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/litellm
EnvironmentFile=/opt/litellm/.env
ExecStart=/opt/litellm/venv/bin/litellm --config /opt/litellm/litellm_config.yaml --host 127.0.0.1 --port ${LITELLM_PORT}
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
)
    lxc_push_file "/etc/systemd/system/litellm-proxy.service" "$unit_content"
    ok "LiteLLM systemd service unit created."

    info "Enabling and starting LiteLLM proxy..."
    lxc_exec "systemctl daemon-reload && systemctl enable litellm-proxy && systemctl start litellm-proxy" \
        || fatal "Failed to enable/start litellm-proxy service."
    ok "LiteLLM proxy service started."

    # Wait for LiteLLM health check
    info "Waiting for LiteLLM to become healthy (up to 30s)..."
    local litellm_healthy=false
    for (( i=1; i<=15; i++ )); do
        if lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/health" &>/dev/null; then
            litellm_healthy=true
            break
        fi
        sleep 2
    done

    if [[ "$litellm_healthy" == true ]]; then
        ok "LiteLLM proxy is healthy."
    else
        if [[ "$AZURE_CONFIGURED" == true ]]; then
            fatal "LiteLLM proxy failed health check after 30 seconds (Azure was configured — this is unexpected)."
        else
            warn "LiteLLM proxy failed health check — expected when Azure is not configured."
            warn "LiteLLM will become healthy once Azure AI Foundry credentials are added."
        fi
    fi

    # ------------------------------------------
    # 5.2 Ensure OpenClaw gateway is running
    # ------------------------------------------
    info "Checking OpenClaw gateway status..."
    local gateway_running=false

    if lxc_exec "openclaw gateway status" 2>/dev/null | grep -qi "running"; then
        gateway_running=true
        ok "OpenClaw gateway is already running."
    else
        info "Starting OpenClaw gateway..."
        lxc_exec "openclaw gateway start" \
            || warn "openclaw gateway start returned non-zero — will check status."

        info "Waiting for OpenClaw gateway to start (up to 30s)..."
        for (( i=1; i<=15; i++ )); do
            if lxc_exec "openclaw gateway status" 2>/dev/null | grep -qi "running"; then
                gateway_running=true
                break
            fi
            sleep 2
        done
    fi

    if [[ "$gateway_running" != true ]]; then
        fatal "OpenClaw gateway failed to start after 30 seconds."
    fi
    ok "OpenClaw gateway is running."

    ok "Phase 5 complete — all services up and running."
}

#---------------------------------------
# Phase 6: Validation Gauntlet
#---------------------------------------
phase_validate() {
    step "Phase 6: Validation Gauntlet"

    # Do NOT destroy the fully-configured container if a validation check fails
    CLEANUP_NEEDED=false

    local checks_passed=0 checks_failed=0 checks_warned=0

    # Helper: run_check <name> <required|optional> <command_string>
    # Command is eval'd in the current shell. Must return 0 for pass.
    run_check() {
        local name="$1" level="$2" cmd="$3"
        info "Check: $name"
        local output=""
        if output=$(eval "$cmd" 2>&1); then
            ok "  PASS — $name"
            (( checks_passed++ )) || true
        else
            if [[ "$level" == "required" ]]; then
                err "  FAIL — $name"
                [[ -n "$output" ]] && err "        $output"
                (( checks_failed++ )) || true
            else
                warn "  WARN — $name (optional, continuing)"
                [[ -n "$output" ]] && warn "        $output"
                (( checks_warned++ )) || true
            fi
        fi
    }

    # 1. OpenClaw binary
    run_check "OpenClaw binary" required \
        'lxc_exec "openclaw --version"'

    # 2. openclaw doctor
    run_check "openclaw doctor" required \
        'lxc_exec "openclaw doctor --non-interactive 2>&1; echo EXIT_CODE=\$?" | { output=$(cat); echo "$output" | grep -q "EXIT_CODE=0" && ! echo "$output" | grep -qi "error"; }'

    # 3. Gateway running
    run_check "Gateway running" required \
        'lxc_exec "openclaw gateway status" 2>&1 | grep -Eqi "running|online|active"'

    # 4. LiteLLM health
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        run_check "LiteLLM health" required \
            "lxc_exec 'curl -sf http://127.0.0.1:${LITELLM_PORT}/health'"
    else
        run_check "LiteLLM health" optional \
            "lxc_exec 'curl -sf http://127.0.0.1:${LITELLM_PORT}/health'"
    fi

    # 5. Copilot model test — accept any non-error response
    run_check "Copilot model test" required \
        'lxc_exec "openclaw models test github-copilot/gpt-4o --prompt '"'"'Reply with exactly: OPENCLAW_TEST_OK'"'"' --timeout 30"'

    # 6. Azure model test (only if configured)
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        info "Testing Azure AI Foundry model..."
        lxc_exec "printf '{\"model\":\"%s\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply OK\"}],\"max_tokens\":5}' '${AZURE_FIRST_MODEL}' > /tmp/azure_test.json"
        run_check "Azure model test" optional \
            "lxc_exec \"curl -sf http://127.0.0.1:${LITELLM_PORT}/v1/chat/completions -H 'Content-Type: application/json' -H 'Authorization: Bearer ${LITELLM_MASTER_KEY}' -d @/tmp/azure_test.json\" | grep -q 'choices'"
        lxc_exec "rm -f /tmp/azure_test.json" || true
    fi

    # 7. Telegram bot token
    run_check "Telegram bot token" required \
        "curl -sf 'https://api.telegram.org/bot${TELEGRAM_TOKEN}/getMe' | grep -q '\"ok\":true'"

    # 8. Bootstrap fallback
    run_check "Bootstrap fallback" required \
        'lxc_exec "openclaw models test github-copilot/gpt-4o --timeout 30"'

    # 9. Telegram channel
    run_check "Telegram channel" required \
        'lxc_exec "openclaw channels status --probe" 2>&1 | grep -Eqi "telegram.*(connected|online|ok)"'

    # --- Summary ---
    echo ""
    echo -e "${BOLD}Validation Summary${NC}"
    echo -e "  ${GREEN}Passed:${NC}  $checks_passed"
    echo -e "  ${RED}Failed:${NC}  $checks_failed"
    echo -e "  ${YELLOW}Warned:${NC}  $checks_warned"

    if (( checks_failed > 0 )); then
        fatal "Validation gauntlet failed — $checks_failed required check(s) did not pass."
    fi

    ok "Phase 6 complete — all validation checks passed."
}

#---------------------------------------
# Phase 7: Summary
#---------------------------------------
phase_summary() {
    step "Phase 7: Installation Complete"

    local azure_info="Not configured"
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        local azure_models
        azure_models=$(lxc_exec "grep model_name /opt/litellm/litellm_config.yaml 2>/dev/null" \
            | sed 's/.*model_name: //' | paste -sd', ' -)
        azure_info="${azure_models:-$AZURE_FIRST_MODEL} (via LiteLLM on port $LITELLM_PORT)"
    fi

    echo ""
    echo -e "${GREEN}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║${NC}  ${BOLD}OpenClaw Installation Complete${NC}                               ${GREEN}║${NC}"
    echo -e "${GREEN}╠════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Container ID:    ${BOLD}${CTID}${NC}                                          ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Container IP:    ${BOLD}${LXC_IP}${NC}                                  ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Hostname:        ${BOLD}${LXC_HOSTNAME}${NC}                                    ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Telegram Bot:    ${BOLD}@${BOT_USERNAME}${NC}                               ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Primary Model:   github-copilot/gpt-4o                        ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Fallback Model:  github-copilot/gpt-4o                        ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  Azure Models:    ${azure_info}    ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}╠════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${GREEN}║${NC}  ${BOLD}How to use:${NC}                                                  ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    Open Telegram and message @${BOT_USERNAME}                    ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  ${BOLD}Useful commands (run inside CT ${CTID}):${NC}                        ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    pct enter ${CTID}                                              ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    openclaw gateway status                                      ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    openclaw doctor                                              ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    openclaw models list                                         ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    journalctl -u litellm-proxy -f                               ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}  ${BOLD}Config files:${NC}                                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    /root/.openclaw/openclaw.json                                ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    /opt/litellm/litellm_config.yaml                             ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}    /opt/litellm/.env                                            ${GREEN}║${NC}"
    echo -e "${GREEN}║${NC}                                                                ${GREEN}║${NC}"
    echo -e "${GREEN}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    # Write the same info to Proxmox container notes (visible in PVE web UI)
    info "Writing container notes to Proxmox..."
    local install_date
    install_date=$(date '+%Y-%m-%d %H:%M')
    local notes
    notes=$(cat <<EOF
# OpenClaw (CT ${CTID})
Installed: ${install_date}

## Connection
- **IP:** ${LXC_IP}
- **Telegram Bot:** @${BOT_USERNAME}

## Models
- **Primary:** github-copilot/gpt-4o
- **Fallback:** github-copilot/gpt-4o (bootstrap)
- **Azure:** ${azure_info}

## Quick Reference
\`\`\`
pct enter ${CTID}
openclaw gateway status
openclaw doctor
openclaw models list
journalctl -u litellm-proxy -f
\`\`\`

## Config Files
- /root/.openclaw/openclaw.json
- /opt/litellm/litellm_config.yaml
- /opt/litellm/.env

## Services
- openclaw-gateway (managed by openclaw daemon)
- litellm-proxy.service (systemd)
EOF
)
    pct set "$CTID" --description "$notes"
    ok "Container notes written (visible in Proxmox web UI)."
}

#---------------------------------------
# Main
#---------------------------------------
main() {
    echo ""
    echo -e "${BOLD}OpenClaw Installer for Proxmox 9${NC}"
    echo ""
    phase_preflight
    phase_create_lxc
    phase_install_software
    phase_configure
    phase_setup_services
    phase_validate
    phase_summary
}
main "$@"
