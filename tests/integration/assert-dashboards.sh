#!/usr/bin/env bash
# tests/integration/assert-dashboards.sh <result-json>
# Verifies dashboards deployment (Vervet + Hotwash).
#
# Checks:
#   1. Result JSON has dashboards component with status=deployed
#   2. http://<host_ip>/vervet/ returns 2xx/3xx
#   3. http://<host_ip>/hotwash/ returns 2xx/3xx

set -euo pipefail

RESULT="${1:-}"
[[ -n "${RESULT}" ]] || { echo "usage: $0 <result-json>" >&2; exit 64; }
[[ -f "${RESULT}" ]] || { echo "result file not found: ${RESULT}" >&2; exit 2; }

log()  { printf '[assert-dash] %s\n' "$*"; }
fail() { printf '[assert-dash] FAIL: %s\n' "$*" >&2; exit 1; }

log "verifying ${RESULT}"

# Check 1: status
status="$(jq -r '.components[] | select(.name == "dashboards") | .status' "${RESULT}")"
[[ "${status}" == "deployed" ]] || fail "dashboards status='${status}', expected 'deployed'"
log "status=deployed"

# Extract host IP
host_ip="$(jq -r '.components[] | select(.name == "dashboards") | .host_ip // .lxc.ip // empty' "${RESULT}")"
[[ -n "${host_ip}" && "${host_ip}" != "null" ]] || fail "host_ip missing in result JSON"
log "host_ip=${host_ip}"

# Check 2: Vervet
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "http://${host_ip}/vervet/")"
(( code >= 200 && code < 400 )) || fail "Vervet http://${host_ip}/vervet/ -> HTTP ${code}"
log "Vervet http://${host_ip}/vervet/ -> HTTP ${code}"

# Check 3: Hotwash
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "http://${host_ip}/hotwash/")"
(( code >= 200 && code < 400 )) || fail "Hotwash http://${host_ip}/hotwash/ -> HTTP ${code}"
log "Hotwash http://${host_ip}/hotwash/ -> HTTP ${code}"

log "PASS"
