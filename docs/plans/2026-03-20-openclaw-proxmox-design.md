# OpenClaw on Proxmox 9 — Design Document

**Date:** 2026-03-20
**Status:** Approved

## Goal

Automate the full deployment of OpenClaw in a Proxmox 9 homelab environment, including LXC creation, software installation, model configuration (GitHub Copilot Enterprise + Azure AI Foundry), Telegram bot integration, and a bootstrap fallback model. The result is a single bash script run on the Proxmox host that produces a fully working OpenClaw instance.

## Hardware Context

- **Host:** Intel i3-12100 (4C/8T), 48 GB RAM, SSD/ZFS, ~500 GB free
- **GPU:** iGPU only (possible discrete GPU later)
- **Network:** DHCP, single bridge (vmbr0)

## Decision: LXC over VM

OpenClaw in gateway mode (cloud APIs, no local inference) is a Node.js daemon with minimal resource needs. LXC wins on:
- Resource efficiency (~512 MB RAM vs ~2 GB for a VM kernel)
- Boot speed (<5 seconds)
- ZFS snapshot friendliness
- Simplicity

A VM would only be warranted for GPU passthrough (local model inference), which isn't needed now.

## LXC Container Spec

| Setting | Value |
|---|---|
| OS Template | Debian 12 (Bookworm) |
| Type | Unprivileged |
| CPU | 2 cores |
| RAM | 2 GB |
| Swap | 512 MB |
| Disk | 20 GB on local-zfs |
| Network | DHCP on vmbr0 |
| Features | nesting=1 |
| Start on boot | Yes |
| CT ID | Auto-detect next available |

## Software Stack

| Component | Version | Purpose |
|---|---|---|
| Node.js | 24.x (NodeSource) | OpenClaw runtime |
| OpenClaw | latest | AI agent |
| LiteLLM Proxy | latest (pip) | Azure AI Foundry bridge |
| Python 3.11+ | Debian default | LiteLLM runtime |

**Systemd services:**
- `openclaw-gateway.service` — main daemon, auto-restart
- `litellm-proxy.service` — Azure proxy on 127.0.0.1:4000, auto-restart
- Dependency: LiteLLM starts before OpenClaw

## Model Configuration

**Provider priority:**

| Priority | Provider | Auth Method |
|---|---|---|
| 1 | GitHub Copilot Enterprise | Device login flow |
| 2 | Azure AI Foundry (via LiteLLM) | API key + endpoint |
| 3 | Bootstrap fallback: `github-copilot/gpt-4o` | Same Copilot auth |

**Bootstrap strategy:** GPT-4o via Copilot is reliably available on all plans and fast. It serves as the fallback if primary models are down or rate-limited.

**GitHub Copilot auth:** Interactive device-login during install. Token auto-refreshes hourly. Script verifies token works before proceeding.

**Azure AI Foundry:** Script prompts for endpoint URL, API key, and deployment names. LiteLLM translates Foundry's API format to OpenAI-compatible format that OpenClaw expects.

## Telegram Integration

- User creates bot via BotFather during install (script prints instructions)
- Script configures OpenClaw Telegram channel with bot token
- Gateway binds to 127.0.0.1 only — no LAN exposure
- Communication is outbound through Telegram Bot API

## Validation Gauntlet

Every check must pass or the script aborts with a clear error message:

| Check | Verifies | Required? |
|---|---|---|
| `openclaw --version` | Binary installed | Yes |
| `openclaw doctor` | Dependencies healthy | Yes |
| `openclaw gateway status` | Daemon running | Yes |
| `curl 127.0.0.1:4000/health` | LiteLLM running | Yes |
| Copilot token test | Auth works, model responds | Yes |
| Azure Foundry test | LiteLLM proxies correctly | Warn only |
| Telegram `getMe` | Bot token valid | Yes |
| Fallback model test | Bootstrap model responds | Yes |
| End-to-end test | Full pipeline Telegram → model → reply | Yes |

## Script Structure

Single bash script (`install-openclaw.sh`) with 7 phases:

1. **Preflight** — verify Proxmox 9, check resources, download template
2. **LXC Creation** — create container with specs above, start, wait for DHCP
3. **Software Install** — Node.js 24, OpenClaw, Python, LiteLLM (via pct exec)
4. **Configuration** — interactive prompts for Copilot login, Azure creds, Telegram token
5. **Service Setup** — systemd units, enable and start both services, configure Telegram channel
6. **Validation Gauntlet** — all checks from table above
7. **Summary** — print IP, status, access instructions

**Error handling:** Every command checks exit code. Failures print clear messages and abort. Failed LXC creation triggers cleanup of the half-created container.

## Security

- Unprivileged LXC (no root on host)
- Gateway binds 127.0.0.1 only
- API keys stored in ~/.openclaw/config.yaml inside LXC (root-only readable)
- LiteLLM binds 127.0.0.1 only
- No inbound ports required
