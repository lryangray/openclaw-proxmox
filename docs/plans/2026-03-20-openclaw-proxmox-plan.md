# OpenClaw on Proxmox 9 — Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Single bash script that creates a Debian 12 LXC on Proxmox 9 and deploys a fully working OpenClaw instance with GitHub Copilot, Azure AI Foundry (via LiteLLM), Telegram bot, and bootstrap fallback model.

**Architecture:** Unprivileged LXC with native Node.js install. OpenClaw gateway + LiteLLM proxy run as systemd services. Interactive prompts collect credentials during install. Validation gauntlet verifies every component before declaring success.

**Tech Stack:** Bash, Proxmox pct/pveam, Node.js 24, npm, Python 3.11, pip, systemd, OpenClaw, LiteLLM

**Design doc:** `docs/plans/2026-03-20-openclaw-proxmox-design.md`

---

### Task 1: Create script skeleton with preflight checks

**Files:**
- Create: `scripts/install-openclaw.sh`

**Step 1: Create the script file with header, config variables, helper functions, and preflight phase**

```bash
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

CTID=""
CLEANUP_NEEDED=false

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
```

**Step 2: Verify the script is syntactically valid**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output (clean syntax)

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add install-openclaw.sh skeleton with preflight checks"
```

---

### Task 2: Add Phase 2 — LXC creation

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the LXC creation phase after `phase_preflight`**

```bash
#---------------------------------------
# Phase 2: Create LXC Container
#---------------------------------------
phase_create_lxc() {
    step "Phase 2: Create LXC Container"

    # Get next available CT ID
    CTID=$(pvesh get /cluster/nextid)
    info "Using CT ID: $CTID"
    CLEANUP_NEEDED=true

    # Create the container
    info "Creating unprivileged Debian 12 LXC..."
    if ! pct create "$CTID" \
        "local:vztmpl/$TEMPLATE_NAME" \
        --hostname "$LXC_HOSTNAME" \
        --ostype debian \
        --unprivileged 1 \
        --cores "$LXC_CORES" \
        --memory "$LXC_MEMORY" \
        --swap "$LXC_SWAP" \
        --rootfs "$LXC_STORAGE:$LXC_DISK_GB" \
        --net0 "name=eth0,bridge=$LXC_BRIDGE,ip=dhcp" \
        --features nesting=1 \
        --onboot 1; then
        fatal "Failed to create LXC container."
    fi
    ok "Container $CTID created."

    # Start the container
    info "Starting container..."
    if ! pct start "$CTID"; then
        fatal "Failed to start container $CTID."
    fi
    ok "Container started."

    # Wait for network (DHCP lease)
    info "Waiting for network..."
    local retries=30
    local ip=""
    while (( retries > 0 )); do
        ip=$(lxc_exec "hostname -I 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)
        if [[ -n "$ip" && "$ip" != "127.0.0.1" ]]; then
            break
        fi
        sleep 2
        (( retries-- ))
    done

    if [[ -z "$ip" || "$ip" == "127.0.0.1" ]]; then
        fatal "Container did not get a DHCP lease after 60 seconds."
    fi
    LXC_IP="$ip"
    ok "Container IP: $LXC_IP"

    # Wait for DNS resolution
    info "Verifying DNS..."
    local dns_retries=10
    while (( dns_retries > 0 )); do
        if lxc_exec "getent hosts deb.nodesource.com" &>/dev/null; then
            break
        fi
        sleep 2
        (( dns_retries-- ))
    done
    if ! lxc_exec "getent hosts deb.nodesource.com" &>/dev/null; then
        fatal "DNS resolution failed inside container. Check your network/DNS config."
    fi
    ok "DNS working."
}
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 2 LXC creation with DHCP and DNS verification"
```

---

### Task 3: Add Phase 3 — Software installation

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the software installation phase**

```bash
#---------------------------------------
# Phase 3: Install Software
#---------------------------------------
phase_install_software() {
    step "Phase 3: Install Software"

    # Update and install base dependencies
    info "Updating packages and installing dependencies..."
    lxc_exec "export DEBIAN_FRONTEND=noninteractive && \
        apt-get update -qq && \
        apt-get upgrade -y -qq && \
        apt-get install -y -qq curl gnupg git python3 python3-pip python3-venv ca-certificates"
    ok "Base dependencies installed."

    # Install Node.js 24
    info "Installing Node.js 24..."
    lxc_exec "curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        | gpg --dearmor -o /usr/share/keyrings/nodesource.gpg && \
        echo 'deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main' \
        | tee /etc/apt/sources.list.d/nodesource.list > /dev/null && \
        apt-get update -qq && \
        apt-get install -y -qq nodejs"

    local node_version
    node_version=$(lxc_exec "node --version" 2>/dev/null)
    if [[ ! "$node_version" =~ ^v24\. ]]; then
        fatal "Expected Node.js 24.x but got: $node_version"
    fi
    ok "Node.js $node_version installed."

    # Install OpenClaw
    info "Installing OpenClaw (this may take a minute)..."
    lxc_exec "npm install -g openclaw@latest 2>&1"

    local oc_version
    oc_version=$(lxc_exec "openclaw --version" 2>/dev/null)
    if [[ -z "$oc_version" ]]; then
        fatal "OpenClaw installation failed — 'openclaw --version' returned nothing."
    fi
    ok "OpenClaw $oc_version installed."

    # Install LiteLLM proxy in a venv
    info "Installing LiteLLM proxy..."
    lxc_exec "python3 -m venv /opt/litellm/venv && \
        /opt/litellm/venv/bin/pip install --quiet 'litellm[proxy]'"

    local litellm_version
    litellm_version=$(lxc_exec "/opt/litellm/venv/bin/litellm --version" 2>/dev/null || true)
    if [[ -z "$litellm_version" ]]; then
        fatal "LiteLLM installation failed."
    fi
    ok "LiteLLM $litellm_version installed."
}
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 3 software installation (Node.js, OpenClaw, LiteLLM)"
```

---

### Task 4: Add Phase 4 — Interactive configuration

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the interactive configuration phase**

```bash
#---------------------------------------
# Phase 4: Interactive Configuration
#---------------------------------------
phase_configure() {
    step "Phase 4: Configuration"

    # Generate LiteLLM master key
    LITELLM_MASTER_KEY="sk-$(openssl rand -hex 16)"
    info "Generated LiteLLM master key."

    #--- GitHub Copilot Authentication ---
    echo ""
    echo -e "${BOLD}GitHub Copilot Setup${NC}"
    echo "This will open a device-login flow. You'll need to:"
    echo "  1. Visit the URL shown"
    echo "  2. Enter the code displayed"
    echo "  3. Authorize the application"
    echo ""
    read -rp "Press Enter to start GitHub Copilot authentication..."

    # Run the onboarding first to create config structure
    lxc_exec "openclaw onboard --install-daemon --non-interactive --flow manual" || true

    # Authenticate GitHub Copilot — this needs interactive TTY
    info "Starting GitHub Copilot device login..."
    lxc_exec_interactive openclaw models auth login-github-copilot

    # Verify Copilot auth worked
    info "Verifying Copilot authentication..."
    local copilot_test
    copilot_test=$(lxc_exec "openclaw models list 2>/dev/null | grep -i copilot" || true)
    if [[ -z "$copilot_test" ]]; then
        fatal "GitHub Copilot authentication failed. No Copilot models found."
    fi
    ok "GitHub Copilot authenticated."

    #--- Azure AI Foundry ---
    echo ""
    echo -e "${BOLD}Azure AI Foundry Setup${NC}"
    echo "You'll need your Azure AI Foundry endpoint URL and API key."
    echo "Find these in the Azure AI Foundry portal under your project's deployment."
    echo ""

    local azure_endpoint=""
    local azure_key=""
    local azure_models=""

    read -rp "Azure AI Foundry endpoint URL (e.g., https://your-resource.services.ai.azure.com/): " azure_endpoint
    if [[ -z "$azure_endpoint" ]]; then
        warn "No Azure endpoint provided. Skipping Azure AI Foundry configuration."
        warn "You can add it later by editing /opt/litellm/litellm_config.yaml inside CT $CTID."
        AZURE_CONFIGURED=false
    else
        read -rsp "Azure AI Foundry API key: " azure_key
        echo ""
        echo ""
        echo "Enter your Azure AI Foundry model deployment names, comma-separated."
        echo "Example: gpt-4o,claude-opus-4-6,gpt-4.1"
        read -rp "Model deployments: " azure_models

        if [[ -z "$azure_key" || -z "$azure_models" ]]; then
            fatal "Azure API key and at least one model deployment are required."
        fi
        AZURE_CONFIGURED=true
    fi

    #--- Telegram Bot ---
    echo ""
    echo -e "${BOLD}Telegram Bot Setup${NC}"
    echo "If you haven't created a bot yet:"
    echo "  1. Open Telegram and message @BotFather"
    echo "  2. Send /newbot"
    echo "  3. Choose a name (e.g., 'My OpenClaw')"
    echo "  4. Choose a username (must end in 'bot', e.g., 'my_openclaw_bot')"
    echo "  5. BotFather will give you a token like: 123456789:ABCdef..."
    echo ""

    local telegram_token=""
    read -rp "Telegram bot token: " telegram_token

    if [[ -z "$telegram_token" ]]; then
        fatal "Telegram bot token is required."
    fi

    # Validate Telegram token
    info "Validating Telegram bot token..."
    local tg_response
    tg_response=$(curl -s "https://api.telegram.org/bot${telegram_token}/getMe")
    if ! echo "$tg_response" | grep -q '"ok":true'; then
        fatal "Telegram bot token is invalid. API response: $tg_response"
    fi
    local bot_username
    bot_username=$(echo "$tg_response" | grep -o '"username":"[^"]*"' | cut -d'"' -f4)
    ok "Telegram bot verified: @$bot_username"

    #--- Write LiteLLM config ---
    info "Writing LiteLLM configuration..."
    local litellm_model_list=""
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        IFS=',' read -ra models_arr <<< "$azure_models"
        for model in "${models_arr[@]}"; do
            model=$(echo "$model" | xargs)  # trim whitespace
            litellm_model_list+="
  - model_name: ${model}
    litellm_params:
      model: azure_ai/${model}
      api_key: os.environ/AZURE_AI_API_KEY
      api_base: os.environ/AZURE_AI_API_BASE"
        done
    fi

    lxc_exec "mkdir -p /opt/litellm && cat > /opt/litellm/litellm_config.yaml << 'LITELLM_EOF'
model_list:${litellm_model_list}

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
LITELLM_EOF"

    # Write LiteLLM env file
    lxc_exec "cat > /opt/litellm/.env << ENV_EOF
AZURE_AI_API_KEY=${azure_key}
AZURE_AI_API_BASE=${azure_endpoint}
LITELLM_MASTER_KEY=${LITELLM_MASTER_KEY}
ENV_EOF
chmod 600 /opt/litellm/.env"

    #--- Write OpenClaw config ---
    info "Writing OpenClaw configuration..."

    # Build the LiteLLM models block for openclaw.json
    local oc_litellm_models=""
    local oc_litellm_allowlist=""
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        IFS=',' read -ra models_arr <<< "$azure_models"
        for model in "${models_arr[@]}"; do
            model=$(echo "$model" | xargs)
            oc_litellm_models+="
          {
            \"id\": \"${model}\",
            \"name\": \"${model} (Azure)\",
            \"reasoning\": false,
            \"input\": [\"text\", \"image\"],
            \"contextWindow\": 128000,
            \"maxTokens\": 8192
          },"
            oc_litellm_allowlist+="
        \"litellm/${model}\": { \"alias\": \"Azure ${model}\" },"
        done
        # Remove trailing commas
        oc_litellm_models="${oc_litellm_models%,}"
        oc_litellm_allowlist="${oc_litellm_allowlist%,}"
    fi

    # Build fallback array
    local fallback_entries='"github-copilot/gpt-4o"'
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        IFS=',' read -ra models_arr <<< "$azure_models"
        local first_azure="${models_arr[0]}"
        first_azure=$(echo "$first_azure" | xargs)
        fallback_entries="\"litellm/${first_azure}\", \"github-copilot/gpt-4o\""
    fi

    lxc_exec "cat > /root/.openclaw/openclaw.json << 'OC_EOF'
{
  \"models\": {
    \"providers\": {
      \"litellm\": {
        \"baseUrl\": \"http://127.0.0.1:${LITELLM_PORT}\",
        \"apiKey\": \"${LITELLM_MASTER_KEY}\",
        \"api\": \"openai-completions\",
        \"models\": [${oc_litellm_models}
        ]
      }
    }
  },
  \"agents\": {
    \"defaults\": {
      \"model\": {
        \"primary\": \"github-copilot/gpt-4o\",
        \"fallbacks\": [${fallback_entries}]
      },
      \"models\": {
        \"github-copilot/gpt-4o\": { \"alias\": \"Copilot GPT-4o\" },
        \"github-copilot/gpt-4.1\": { \"alias\": \"Copilot GPT-4.1\" }${oc_litellm_allowlist:+,$oc_litellm_allowlist}
      }
    }
  },
  \"channels\": {
    \"telegram\": {
      \"enabled\": true,
      \"botToken\": \"${telegram_token}\",
      \"dmPolicy\": \"pairing\"
    }
  }
}
OC_EOF
chmod 600 /root/.openclaw/openclaw.json"

    ok "Configuration files written."

    # Store for later phases
    TELEGRAM_TOKEN="$telegram_token"
    BOT_USERNAME="$bot_username"
}
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 4 interactive configuration (Copilot, Azure, Telegram)"
```

---

### Task 5: Add Phase 5 — Systemd service setup

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the service setup phase**

```bash
#---------------------------------------
# Phase 5: Service Setup
#---------------------------------------
phase_setup_services() {
    step "Phase 5: Service Setup"

    #--- LiteLLM systemd service ---
    info "Creating LiteLLM proxy service..."
    lxc_exec "cat > /etc/systemd/system/litellm-proxy.service << 'SVC_EOF'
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
SVC_EOF"

    lxc_exec "systemctl daemon-reload && \
        systemctl enable litellm-proxy && \
        systemctl start litellm-proxy"

    # Wait for LiteLLM to be ready
    info "Waiting for LiteLLM proxy to start..."
    local retries=15
    while (( retries > 0 )); do
        if lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/health" &>/dev/null; then
            break
        fi
        sleep 2
        (( retries-- ))
    done
    if ! lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/health" &>/dev/null; then
        warn "LiteLLM proxy failed to start. Checking logs..."
        lxc_exec "journalctl -u litellm-proxy --no-pager -n 20" || true
        if [[ "$AZURE_CONFIGURED" == true ]]; then
            fatal "LiteLLM proxy is not healthy. Check the logs above."
        else
            warn "LiteLLM proxy not running (Azure not configured). Continuing..."
        fi
    else
        ok "LiteLLM proxy running on 127.0.0.1:${LITELLM_PORT}."
    fi

    #--- OpenClaw gateway service ---
    # OpenClaw installs its own daemon via onboard, but we ensure it's running
    info "Ensuring OpenClaw gateway is running..."
    local gw_status
    gw_status=$(lxc_exec "openclaw gateway status --json 2>/dev/null" || true)
    if echo "$gw_status" | grep -q '"running":true'; then
        ok "OpenClaw gateway already running."
    else
        info "Starting OpenClaw gateway..."
        lxc_exec "openclaw gateway start" || fatal "Failed to start OpenClaw gateway."

        # Wait for gateway
        local gw_retries=15
        while (( gw_retries > 0 )); do
            gw_status=$(lxc_exec "openclaw gateway status --json 2>/dev/null" || true)
            if echo "$gw_status" | grep -q '"running":true'; then
                break
            fi
            sleep 2
            (( gw_retries-- ))
        done
        if ! echo "$gw_status" | grep -q '"running":true'; then
            fatal "OpenClaw gateway failed to start."
        fi
        ok "OpenClaw gateway running."
    fi
}
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 5 systemd service setup (LiteLLM + OpenClaw)"
```

---

### Task 6: Add Phase 6 — Validation gauntlet

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the validation gauntlet phase**

```bash
#---------------------------------------
# Phase 6: Validation Gauntlet
#---------------------------------------
phase_validate() {
    step "Phase 6: Validation Gauntlet"

    local pass=0
    local fail=0
    local warn_count=0

    run_check() {
        local name="$1"
        local required="$2"  # "required" or "optional"
        local cmd="$3"

        if eval "$cmd" &>/dev/null; then
            ok "PASS: $name"
            (( pass++ ))
        elif [[ "$required" == "required" ]]; then
            err "FAIL: $name"
            (( fail++ ))
        else
            warn "WARN: $name (optional — skipped)"
            (( warn_count++ ))
        fi
    }

    # Check 1: OpenClaw binary
    run_check "openclaw --version" "required" \
        'lxc_exec "openclaw --version"'

    # Check 2: openclaw doctor
    info "Running openclaw doctor (this may take a moment)..."
    local doctor_output
    doctor_output=$(lxc_exec "openclaw doctor --non-interactive 2>&1" || true)
    if echo "$doctor_output" | grep -qiE "(error|critical|fatal)"; then
        err "FAIL: openclaw doctor reported errors:"
        echo "$doctor_output" | grep -iE "(error|critical|fatal)" | head -5
        (( fail++ ))
    else
        ok "PASS: openclaw doctor"
        (( pass++ ))
    fi

    # Check 3: Gateway status
    run_check "OpenClaw gateway running" "required" \
        'lxc_exec "openclaw gateway status" | grep -qi "running\|online\|active"'

    # Check 4: LiteLLM health
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        run_check "LiteLLM proxy healthy" "required" \
            'lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/health"'
    else
        run_check "LiteLLM proxy healthy" "optional" \
            'lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/health"'
    fi

    # Check 5: GitHub Copilot model test
    info "Testing GitHub Copilot model (sending test prompt)..."
    local copilot_response
    copilot_response=$(lxc_exec "openclaw models test github-copilot/gpt-4o --prompt 'Reply with exactly: OPENCLAW_TEST_OK' --timeout 30 2>&1" || true)
    if echo "$copilot_response" | grep -q "OPENCLAW_TEST_OK"; then
        ok "PASS: GitHub Copilot model responds correctly"
        (( pass++ ))
    elif [[ -n "$copilot_response" && ! "$copilot_response" =~ (error|Error|failed) ]]; then
        ok "PASS: GitHub Copilot model responded (response didn't match exactly, but model is working)"
        (( pass++ ))
    else
        err "FAIL: GitHub Copilot model test failed"
        err "Response: $copilot_response"
        (( fail++ ))
    fi

    # Check 6: Azure AI Foundry test (via LiteLLM)
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        info "Testing Azure AI Foundry model (via LiteLLM)..."
        local azure_response
        IFS=',' read -ra models_arr <<< "$azure_models"
        local test_model="${models_arr[0]}"
        test_model=$(echo "$test_model" | xargs)
        azure_response=$(lxc_exec "curl -sf http://127.0.0.1:${LITELLM_PORT}/v1/chat/completions \
            -H 'Content-Type: application/json' \
            -H 'Authorization: Bearer ${LITELLM_MASTER_KEY}' \
            -d '{\"model\": \"${test_model}\", \"messages\": [{\"role\": \"user\", \"content\": \"Reply with exactly: AZURE_TEST_OK\"}], \"max_tokens\": 20}' \
            2>&1" || true)
        if echo "$azure_response" | grep -q "choices"; then
            ok "PASS: Azure AI Foundry model responds via LiteLLM"
            (( pass++ ))
        else
            warn "WARN: Azure AI Foundry test failed (may need endpoint verification)"
            warn "Response: $azure_response"
            (( warn_count++ ))
        fi
    fi

    # Check 7: Telegram bot connectivity
    run_check "Telegram bot token valid" "required" \
        'curl -sf "https://api.telegram.org/bot${TELEGRAM_TOKEN}/getMe" | grep -q "ok.*true"'

    # Check 8: Bootstrap fallback model
    info "Testing bootstrap fallback model (github-copilot/gpt-4o)..."
    run_check "Bootstrap fallback model responds" "required" \
        'lxc_exec "openclaw models test github-copilot/gpt-4o --timeout 30"'

    # Check 9: Telegram channel status
    run_check "Telegram channel configured in OpenClaw" "required" \
        'lxc_exec "openclaw channels status --probe 2>&1" | grep -qi "telegram.*connected\|telegram.*online\|telegram.*ok"'

    # Results summary
    echo ""
    step "Validation Results"
    ok "Passed: $pass"
    if (( warn_count > 0 )); then
        warn "Warnings: $warn_count"
    fi
    if (( fail > 0 )); then
        err "Failed: $fail"
        echo ""
        fatal "Validation gauntlet failed. Fix the errors above and re-run, or check logs with: pct exec $CTID -- journalctl -u openclaw-gateway -u litellm-proxy --no-pager"
    fi

    ok "All required checks passed!"
    CLEANUP_NEEDED=false
}
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 6 validation gauntlet with all health checks"
```

---

### Task 7: Add Phase 7 — Summary and main entrypoint

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Add the summary phase and main function**

```bash
#---------------------------------------
# Phase 7: Summary
#---------------------------------------
phase_summary() {
    step "Phase 7: Installation Complete!"

    echo ""
    echo -e "${GREEN}${BOLD}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}${BOLD}║              OpenClaw Installation Complete!               ║${NC}"
    echo -e "${GREEN}${BOLD}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${BOLD}Container ID:${NC}    $CTID"
    echo -e "  ${BOLD}Container IP:${NC}    $LXC_IP"
    echo -e "  ${BOLD}Hostname:${NC}        $LXC_HOSTNAME"
    echo -e "  ${BOLD}Telegram Bot:${NC}    @$BOT_USERNAME"
    echo ""
    echo -e "  ${BOLD}Primary Model:${NC}   github-copilot/gpt-4o"
    echo -e "  ${BOLD}Fallback Model:${NC}  github-copilot/gpt-4o (bootstrap)"
    if [[ "$AZURE_CONFIGURED" == true ]]; then
        echo -e "  ${BOLD}Azure Models:${NC}    via LiteLLM on 127.0.0.1:${LITELLM_PORT}"
    fi
    echo ""
    echo -e "  ${BOLD}How to use:${NC}"
    echo -e "    1. Open Telegram and message @$BOT_USERNAME"
    echo -e "    2. Send any message — OpenClaw will reply via Copilot GPT-4o"
    echo ""
    echo -e "  ${BOLD}Useful commands (run on Proxmox host):${NC}"
    echo -e "    pct exec $CTID -- openclaw gateway status    # Check gateway"
    echo -e "    pct exec $CTID -- openclaw doctor             # Health check"
    echo -e "    pct exec $CTID -- openclaw models list        # List models"
    echo -e "    pct exec $CTID -- journalctl -u litellm-proxy -f  # LiteLLM logs"
    echo ""
    echo -e "  ${BOLD}Config files inside container:${NC}"
    echo -e "    /root/.openclaw/openclaw.json          # OpenClaw config"
    echo -e "    /opt/litellm/litellm_config.yaml       # LiteLLM config"
    echo -e "    /opt/litellm/.env                      # Azure credentials"
    echo ""
}

#---------------------------------------
# Main
#---------------------------------------
main() {
    echo ""
    echo -e "${BOLD}OpenClaw Installer for Proxmox 9${NC}"
    echo -e "This script will create an LXC container and deploy OpenClaw."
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
```

**Step 2: Verify syntax**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 3: Make the script executable**

Run: `chmod +x scripts/install-openclaw.sh`

**Step 4: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "feat: add Phase 7 summary, main entrypoint — script complete"
```

---

### Task 8: End-to-end review and hardening

**Files:**
- Modify: `scripts/install-openclaw.sh`

**Step 1: Review the complete script for edge cases**

Check for and fix:
- Heredoc variable expansion issues (single-quoted `'EOF'` vs unquoted `EOF` — use unquoted where variable substitution is needed inside LXC)
- `set -euo pipefail` interaction with `|| true` patterns
- Proper quoting of all variables inside `lxc_exec` calls (nested quoting)
- Ensure `AZURE_CONFIGURED` is initialized to `false` at the top of the script
- Ensure `LXC_IP`, `TELEGRAM_TOKEN`, `BOT_USERNAME` are declared before use
- Ensure the cleanup trap doesn't fire on success (CLEANUP_NEEDED=false)

**Step 2: Add missing variable declarations to the top of the script**

After the Configuration section, add:
```bash
#---------------------------------------
# Runtime state (set during execution)
#---------------------------------------
TEMPLATE_NAME=""
LXC_IP=""
TELEGRAM_TOKEN=""
BOT_USERNAME=""
AZURE_CONFIGURED=false
```

**Step 3: Fix heredoc quoting in phase_configure**

The `openclaw.json` and `litellm_config.yaml` heredocs use single-quoted delimiters (`'OC_EOF'`) but contain bash variables that need expansion. Change to unquoted delimiters where variables must be substituted, and ensure proper escaping of literal JSON.

Review each heredoc:
- `/opt/litellm/litellm_config.yaml` — uses `litellm_model_list` variable → needs unquoted `LITELLM_EOF`
- `/opt/litellm/.env` — uses variables → needs unquoted `ENV_EOF`
- `/root/.openclaw/openclaw.json` — uses many variables → needs unquoted `OC_EOF`
- Systemd unit file — no variables inside → keep quoted `'SVC_EOF'` BUT the `${LITELLM_PORT}` needs expansion → change to unquoted

**Step 4: Verify syntax after all fixes**

Run: `bash -n scripts/install-openclaw.sh`
Expected: No output

**Step 5: Commit**

```bash
git add scripts/install-openclaw.sh
git commit -m "fix: harden script — heredoc quoting, variable initialization, edge cases"
```

---

### Task 9: Write test harness

**Files:**
- Create: `scripts/test-install-openclaw.sh`

**Step 1: Create a dry-run / mock test script**

This script validates everything we can check WITHOUT a real Proxmox host:

```bash
#!/usr/bin/env bash
set -euo pipefail

# Test harness for install-openclaw.sh
# Validates: syntax, shellcheck, heredoc generation, config output

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

PASS=0
FAIL=0

check() {
    local name="$1"
    shift
    if "$@" &>/dev/null; then
        echo -e "${GREEN}PASS${NC}: $name"
        (( PASS++ ))
    else
        echo -e "${RED}FAIL${NC}: $name"
        (( FAIL++ ))
    fi
}

SCRIPT="scripts/install-openclaw.sh"

echo "Testing $SCRIPT"
echo "========================="

# Syntax check
check "bash -n syntax validation" bash -n "$SCRIPT"

# ShellCheck (if available)
if command -v shellcheck &>/dev/null; then
    check "shellcheck lint" shellcheck -S warning "$SCRIPT"
else
    echo "SKIP: shellcheck not installed"
fi

# Verify script is executable
check "script is executable" test -x "$SCRIPT"

# Verify all phases are defined
check "phase_preflight defined" grep -q "^phase_preflight()" "$SCRIPT"
check "phase_create_lxc defined" grep -q "^phase_create_lxc()" "$SCRIPT"
check "phase_install_software defined" grep -q "^phase_install_software()" "$SCRIPT"
check "phase_configure defined" grep -q "^phase_configure()" "$SCRIPT"
check "phase_setup_services defined" grep -q "^phase_setup_services()" "$SCRIPT"
check "phase_validate defined" grep -q "^phase_validate()" "$SCRIPT"
check "phase_summary defined" grep -q "^phase_summary()" "$SCRIPT"
check "main defined" grep -q "^main()" "$SCRIPT"

# Verify main calls all phases in order
check "main calls all phases" bash -c '
    phases=$(grep "phase_" '"$SCRIPT"' | grep -v "^phase_\|^#\|echo\|info\|ok\|err\|warn" | head -7)
    echo "$phases" | grep -q "phase_preflight" && \
    echo "$phases" | grep -q "phase_create_lxc" && \
    echo "$phases" | grep -q "phase_install_software" && \
    echo "$phases" | grep -q "phase_configure" && \
    echo "$phases" | grep -q "phase_setup_services" && \
    echo "$phases" | grep -q "phase_validate" && \
    echo "$phases" | grep -q "phase_summary"
'

# Verify cleanup trap is set
check "cleanup trap registered" grep -q "trap cleanup EXIT" "$SCRIPT"

# Verify set -euo pipefail
check "strict mode enabled" head -3 "$SCRIPT" | grep -q "set -euo pipefail"

# Verify no hardcoded template version
check "no hardcoded Debian template version" bash -c '! grep -q "debian-12-standard_12\.[0-9]" '"$SCRIPT"''

# Verify LiteLLM binds to localhost only
check "LiteLLM binds to 127.0.0.1" grep -q "\-\-host 127.0.0.1" "$SCRIPT"

# Results
echo ""
echo "========================="
echo -e "Results: ${GREEN}${PASS} passed${NC}, ${RED}${FAIL} failed${NC}"

if (( FAIL > 0 )); then
    exit 1
fi
```

**Step 2: Run the test harness**

Run: `bash scripts/test-install-openclaw.sh`
Expected: All checks pass

**Step 3: Commit**

```bash
git add scripts/test-install-openclaw.sh
git commit -m "test: add test harness for install-openclaw.sh"
```
