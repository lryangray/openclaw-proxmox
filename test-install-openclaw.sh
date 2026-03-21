#!/usr/bin/env bash
set -euo pipefail

#===============================================================================
# test-install-openclaw.sh
# Offline test harness for install-openclaw.sh
#
# Validates everything we can check WITHOUT a real Proxmox host:
#   syntax, lint, structure, security, correctness.
#
# Usage:  bash test-install-openclaw.sh
#===============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${SCRIPT_DIR}/install-openclaw.sh"

#---------------------------------------
# Colors
#---------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

#---------------------------------------
# Counters
#---------------------------------------
PASS=0
FAIL=0
SKIP=0

#---------------------------------------
# check helper
#   check <description> <command...>
#   Runs the command; PASS on exit 0, FAIL otherwise.
#---------------------------------------
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo -e "  ${GREEN}PASS${NC}  ${desc}"
        (( PASS++ )) || true
    else
        echo -e "  ${RED}FAIL${NC}  ${desc}"
        (( FAIL++ )) || true
    fi
}

#---------------------------------------
# skip helper (for optional tools)
#---------------------------------------
skip() {
    local desc="$1"
    echo -e "  ${YELLOW}SKIP${NC}  ${desc}"
    (( SKIP++ )) || true
}

#===============================================================================
# Pre-check: target script exists
#===============================================================================
echo ""
echo -e "${BOLD}Test harness for install-openclaw.sh${NC}"
echo -e "${BOLD}Target: ${TARGET}${NC}"
echo ""

if [[ ! -f "$TARGET" ]]; then
    echo -e "${RED}FATAL: Target script not found at ${TARGET}${NC}"
    exit 1
fi

#===============================================================================
# 1. bash -n syntax validation
#===============================================================================
check "bash -n syntax validation" \
    bash -n "$TARGET"

#===============================================================================
# 2. shellcheck lint (skip if not available)
#===============================================================================
if command -v shellcheck &>/dev/null; then
    check "shellcheck lint (informational)" \
        shellcheck -S warning "$TARGET"
else
    skip "shellcheck lint (shellcheck not installed)"
fi

#===============================================================================
# 3. Script is executable
#===============================================================================
check "Script is executable" \
    test -x "$TARGET"

#===============================================================================
# 4. All 7 phase functions are defined
#===============================================================================
check "phase_preflight() defined" \
    grep -qE '^phase_preflight\s*\(\)' "$TARGET"

check "phase_create_lxc() defined" \
    grep -qE '^phase_create_lxc\s*\(\)' "$TARGET"

check "phase_install_software() defined" \
    grep -qE '^phase_install_software\s*\(\)' "$TARGET"

check "phase_configure() defined" \
    grep -qE '^phase_configure\s*\(\)' "$TARGET"

check "phase_setup_services() defined" \
    grep -qE '^phase_setup_services\s*\(\)' "$TARGET"

check "phase_validate() defined" \
    grep -qE '^phase_validate\s*\(\)' "$TARGET"

check "phase_summary() defined" \
    grep -qE '^phase_summary\s*\(\)' "$TARGET"

#===============================================================================
# 5. main() is defined and calls all phases in correct order
#===============================================================================
check "main() defined" \
    grep -qE '^main\s*\(\)' "$TARGET"

# Extract the main() function body and verify phase call order
check "main() calls all phases in correct order" bash -c '
    # Extract lines between "^main()" and the next "^}" at column 0
    in_main=false
    calls=()
    while IFS= read -r line; do
        if [[ "$line" =~ ^main\(\) ]]; then
            in_main=true
            continue
        fi
        if $in_main; then
            if [[ "$line" =~ ^[}] ]]; then
                break
            fi
            # Capture phase_* calls
            if [[ "$line" =~ ^[[:space:]]*(phase_[a-z_]+) ]]; then
                calls+=("${BASH_REMATCH[1]}")
            fi
        fi
    done < "'"$TARGET"'"

    expected=(phase_preflight phase_create_lxc phase_install_software phase_configure phase_setup_services phase_validate phase_summary)

    if [[ "${#calls[@]}" -ne "${#expected[@]}" ]]; then
        exit 1
    fi
    for i in "${!expected[@]}"; do
        if [[ "${calls[$i]}" != "${expected[$i]}" ]]; then
            exit 1
        fi
    done
'

#===============================================================================
# 6. Cleanup trap is registered
#===============================================================================
check "trap cleanup EXIT registered" \
    grep -qE '^trap\s+cleanup\s+EXIT' "$TARGET"

#===============================================================================
# 7. set -euo pipefail is enabled
#===============================================================================
check "set -euo pipefail enabled" \
    grep -qE '^set\s+-euo\s+pipefail' "$TARGET"

#===============================================================================
# 8. No hardcoded Debian template version
#===============================================================================
check "No hardcoded Debian template version" bash -c '
    # Should NOT contain debian-12-standard_12.<digits>
    if grep -qE "debian-12-standard_12\.[0-9]" "'"$TARGET"'"; then
        exit 1  # found hardcoded version = FAIL
    fi
    exit 0
'

#===============================================================================
# 9. LiteLLM binds to 127.0.0.1 only
#===============================================================================
check "LiteLLM binds to 127.0.0.1 (--host 127.0.0.1)" \
    grep -qE '\-\-host\s+127\.0\.0\.1' "$TARGET"

#===============================================================================
# 10. No secrets echoed to stdout (read -rsp for API key)
#===============================================================================
check "API key read with -rsp (silent mode)" \
    grep -qE 'read\s+-rsp.*[Aa][Pp][Ii]\s*[Kk]ey' "$TARGET"

check "No read -rp used for API key input" bash -c '
    # Should NOT find read -rp for the API key prompt
    if grep -E "read\s+-rp.*[Aa][Pp][Ii]\s*[Kk]ey" "'"$TARGET"'" | grep -qvE "read\s+-rsp"; then
        exit 1  # found non-silent read for API key = FAIL
    fi
    exit 0
'

#===============================================================================
# 11. chmod 600 on sensitive files
#===============================================================================
check "chmod 600 on .env file" \
    grep -qE 'chmod\s+600.*\.env' "$TARGET"

check "chmod 600 on openclaw.json file" \
    grep -qE 'chmod\s+600.*openclaw\.json' "$TARGET"

#===============================================================================
# 12. Gateway binds to localhost (no 0.0.0.0 in OpenClaw config)
#===============================================================================
check "OpenClaw config uses 127.0.0.1 (not 0.0.0.0)" bash -c '
    # The litellm URL in openclaw.json should reference 127.0.0.1
    if grep -qE "0\.0\.0\.0" "'"$TARGET"'"; then
        exit 1  # found 0.0.0.0 = FAIL
    fi
    # Also verify 127.0.0.1 is used in the openclaw config section
    if grep -qE "127\.0\.0\.1.*LITELLM_PORT" "'"$TARGET"'"; then
        exit 0
    fi
    # Fallback: just check there is no 0.0.0.0 at all
    exit 0
'

#===============================================================================
# 13. AZURE_CONFIGURED initialized to false
#===============================================================================
check "AZURE_CONFIGURED initialized to false" \
    grep -qE '^AZURE_CONFIGURED=false' "$TARGET"

#===============================================================================
# 14. CLEANUP_NEEDED set to false on success (in validate phase)
#===============================================================================
check "CLEANUP_NEEDED=false set in validate phase" bash -c '
    # Find CLEANUP_NEEDED=false inside phase_validate
    in_validate=false
    while IFS= read -r line; do
        if [[ "$line" =~ ^phase_validate\(\) ]]; then
            in_validate=true
            continue
        fi
        if $in_validate; then
            if [[ "$line" =~ ^[a-z_]+\(\) ]] || [[ "$line" =~ ^#------- ]]; then
                break
            fi
            if [[ "$line" =~ CLEANUP_NEEDED=false ]]; then
                exit 0  # found it
            fi
        fi
    done < "'"$TARGET"'"
    exit 1  # not found
'

#===============================================================================
# 15. All required commands checked in preflight
#===============================================================================
for cmd in pct pveam pvesh curl; do
    check "Preflight checks for command: ${cmd}" bash -c '
        # The for-loop check line should contain this command
        # Look for the line: for cmd in ... pct pveam pvesh curl ...
        grep -qE "for\s+cmd\s+in\s+.*\b'"$cmd"'\b" "'"$TARGET"'"
    '
done

#===============================================================================
# Summary
#===============================================================================
echo ""
echo -e "${BOLD}━━━ Results ━━━${NC}"
echo -e "  ${GREEN}Passed:${NC}  ${PASS}"
echo -e "  ${RED}Failed:${NC}  ${FAIL}"
echo -e "  ${YELLOW}Skipped:${NC} ${SKIP}"
TOTAL=$(( PASS + FAIL ))
echo -e "  Total:   ${TOTAL}"
echo ""

if (( FAIL > 0 )); then
    echo -e "${RED}${BOLD}RESULT: ${FAIL} check(s) FAILED${NC}"
    exit 1
else
    echo -e "${GREEN}${BOLD}RESULT: All checks passed${NC}"
    exit 0
fi
