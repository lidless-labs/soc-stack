#!/usr/bin/env bash
# tests/integration/assert-mcp.sh <result-json>
# Verifies the MCP endpoints recorded in result JSON (seven defaults or opt-in set).
# Checks deployed status, non-empty endpoint URLs/tokens, and HTTP responses.

set -euo pipefail

RESULT="${1:-}"
[[ -n "${RESULT}" ]] || { echo "usage: $0 <result-json>" >&2; exit 64; }
[[ -f "${RESULT}" ]] || { echo "result file not found: ${RESULT}" >&2; exit 2; }

log()  { printf '[assert-mcp] %s\n' "$*"; }
fail() { printf '[assert-mcp] FAIL: %s\n' "$*" >&2; exit 1; }

log "verifying ${RESULT}"

# Check 1: status
status="$(jq -r '.components[] | select(.name == "mcp") | .status' "${RESULT}")"
[[ "${status}" == "deployed" ]] || fail "mcp status='${status}', expected 'deployed'"
log "status=deployed"

# The deployed result is the source of truth, including endpoint addresses/ports.
endpoint_count="$(jq -er '.components[] | select(.name == "mcp") | .mcp_endpoints |
  if type == "array" and length > 0 then length else error("missing MCP endpoints") end' "${RESULT}")" \
  || fail "missing or empty mcp_endpoints"
log "mcp_endpoints count=${endpoint_count}"

empty_entries="$(jq -r '
  .components[] | select(.name == "mcp") | .mcp_endpoints[] |
  select((.url // "" | length) == 0 or (.token // "" | length) == 0) |
  .name // "unknown"
' "${RESULT}")"
[[ -z "${empty_entries}" ]] || fail "mcp_endpoints with empty url or token: ${empty_entries}"
log "all ${endpoint_count} mcp_endpoints have non-empty url and token"

# Check 3: each recorded endpoint responds
# Give mcp-proxy up to 60s to bind the selected ports (it takes 5-15s per server
# on first start; on a fresh deploy the assertion can run before they're ready)
log "waiting up to 60s for MCP SSE ports to come online"
all_up_after=""
for grace in 0 5 10 15 20 30 45 60; do
  all_up=1
  while IFS= read -r endpoint; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${endpoint}" 2>/dev/null || echo 000)"
    if [[ "${code}" == "000" ]] || (( code >= 500 )); then
      all_up=0
      break
    fi
  done < <(jq -r '.components[] | select(.name == "mcp") | .mcp_endpoints[].url' "${RESULT}")
  if [[ "${all_up}" -eq 1 ]]; then
    all_up_after="${grace}"
    break
  fi
  sleep $(( grace == 0 ? 5 : 5 ))
done

if [[ -n "${all_up_after}" ]]; then
  log "all ${endpoint_count} MCP SSE endpoints responding after ${all_up_after}s grace"
else
  fail "not all ${endpoint_count} MCP SSE endpoints responded within 60s grace"
fi

log "PASS"
