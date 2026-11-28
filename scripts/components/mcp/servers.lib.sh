#!/usr/bin/env bash
# Shared inventory and selection for deploy, verify and integrate.

# Server inventory: name | repo | pinned ref | port | env-key-list | entry-point (node args)
# Entry points match package.json scripts.start at each pinned ref.
# env-key-list documents what env vars integrate.sh will populate later.
# Refs are pinned commit SHAs (supply-chain: a compromised upstream repo
# cannot change what gets deployed). Bump deliberately; SHAs verified
# against each moved repo's main on 2026-11-28 (rapid7/sophos unchanged).
declare -A SERVERS=(
  [wazuh]="https://github.com/lidless-labs/wazuh-mcp.git|0d4078a615ab5a6683c4ce5d78f3abad6839b389|3001|WAZUH_URL,WAZUH_USER,WAZUH_PASSWORD|dist/mcp-bin.js"
  [thehive]="https://github.com/lidless-labs/thehive-mcp.git|2cec14ff11ec91b2a88f6eb382ffd5fa58b9f79e|3002|THEHIVE_URL,THEHIVE_API_KEY|dist/index.js"
  [cortex]="https://github.com/lidless-labs/cortex-mcp.git|7c1bc1e4f5c0d6a501934f29469f386ccc8e6bc7|3003|CORTEX_URL,CORTEX_API_KEY|dist/index.js"
  [misp]="https://github.com/lidless-labs/misp-mcp.git|747087486b52b2b8459ecac9cb208504d14f643d|3004|MISP_URL,MISP_API_KEY|dist/mcp-bin.js"
  [zeek]="https://github.com/lidless-labs/zeek-mcp.git|382fcd005f986fdc311f328f10e2f0f61cb28c9f|3005|ZEEK_LOG_DIR,ZEEK_LOG_FORMAT|dist/index.js"
  [suricata]="https://github.com/lidless-labs/suricata-mcp.git|c102f61647be90b8bff329f77e6778b980efaf55|3006|SURICATA_EVE_PATH|dist/index.js"
  [mitre]="https://github.com/lidless-labs/mitre-mcp.git|5f3e625dc3136e3b129b8f1640bf58343a7696e4|3007|MITRE_DATA_DIR|dist/cli.js mcp"
  [rapid7]="https://github.com/solomonneas/rapid7-mcp.git|a89e2da394bc7fd5cf44af2997a3b93de53b66bf|3008|RAPID7_URL,RAPID7_API_KEY|dist/index.js"
  [sophos]="https://github.com/solomonneas/sophos-mcp.git|90bc28aa34a424d904a4aa9e91cd367809f2740f|3009|SOPHOS_CLIENT_ID,SOPHOS_CLIENT_SECRET|dist/index.js"
)

MCP_DEFAULT_SERVERS=(wazuh thehive cortex misp zeek suricata mitre)
MCP_OPTIONAL_SERVERS=(rapid7 sophos)

mcp_select_servers() {
  MCP_SERVERS=("${MCP_DEFAULT_SERVERS[@]}")
  case "${1:-0}" in
    0) ;;
    1) MCP_SERVERS+=("${MCP_OPTIONAL_SERVERS[@]}") ;;
    *) printf 'SOC_MCP_EXTRA_SERVERS must be 0 or 1\n' >&2; return 2 ;;
  esac
}

# Use the deployed endpoints so later phases need no repeated operator flag.
# This also preserves the nine-server selection in pre-opt-in state files.
mcp_load_deployed_servers() {
  local state_file="$1" name names
  MCP_SERVERS=()
  [[ -f "${state_file}" ]] || {
    printf 'MCP state file missing: %s\n' "${state_file}" >&2; return 2;
  }
  names="$(jq -er '.mcp_endpoints | if type == "array" and length > 0 then .[].name else error("missing MCP endpoints") end' "${state_file}")" || return 2
  while IFS= read -r name; do
    [[ -n "${SERVERS[$name]:-}" ]] || {
      printf 'Unknown deployed MCP server: %s\n' "${name}" >&2; return 2;
    }
    MCP_SERVERS+=("${name}")
  done <<< "${names}"
  [[ "${#MCP_SERVERS[@]}" -gt 0 ]]
}

mcp_server_selected() {
  local name
  for name in "${MCP_SERVERS[@]}"; do
    [[ "${name}" != "$1" ]] || return 0
  done
  return 1
}
