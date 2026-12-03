#!/usr/bin/env bash
# scripts/components/mcp/integrate.sh
# Runs on the Proxmox HOST. Reads peer component state, populates each
# MCP server's environment file, restarts each service.

set -euo pipefail
: "${SOC_STATE_DIR:?}"
log() { printf '[mcp-integrate] %s\n' "$*"; }

MCP_STATE="${SOC_STATE_DIR}/state/mcp.json"
[[ -f "${MCP_STATE}" ]] || { log "mcp state missing, skipping"; exit 0; }
mcp_status="$(jq -r '.status // empty' "${MCP_STATE}")"
[[ "${mcp_status}" == "deployed" ]] || { log "mcp status=${mcp_status}, skipping"; exit 0; }

# shellcheck source=scripts/components/mcp/servers.lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/servers.lib.sh"
mcp_load_deployed_servers "${MCP_STATE}"

mcp_vmid="$(jq -r '.lxc.vmid // empty' "${MCP_STATE}")"
[[ -n "${mcp_vmid}" ]] || { log "mcp has no VMID"; exit 0; }

write_env() (
  local server="$1"; shift
  mcp_server_selected "${server}" || return 0
  # remaining args are KEY=value pairs
  local env_file="/etc/soc-mcp/${server}.env"
  local tmp
  umask 0077
  tmp="$(mktemp)"
  trap 'rm -f -- "${tmp}" "${tmp}.new"' EXIT
  pct exec "${mcp_vmid}" -- cat "${env_file}" > "${tmp}" 2>/dev/null || true
  # Rebuild line-by-line instead of sed: credential values must never be
  # interpolated into a sed expression (delimiters/backrefs corrupt the file).
  local kv key
  for kv in "$@"; do
    key="${kv%%=*}"
    if grep -q "^${key}=" "${tmp}"; then
      grep -v "^${key}=" "${tmp}" > "${tmp}.new" || [[ $? -eq 1 ]] || return 1
      mv -- "${tmp}.new" "${tmp}"
    fi
    printf '%s\n' "${kv}" >> "${tmp}"
  done
  pct push "${mcp_vmid}" "${tmp}" "${env_file}" --perms 0600
  pct exec "${mcp_vmid}" -- systemctl restart "soc-mcp-${server}.service"
)

save_wazuh_api_credentials() (
  local state="$1" user="$2" tmp
  tmp="$(mktemp "${state}.XXXXXX")"
  trap 'rm -f -- "${tmp}"' EXIT
  jq --arg user "${user}" --rawfile pass /dev/stdin \
    '.api_credentials = {user: $user, password: $pass}' "${state}" > "${tmp}"
  mv -fT -- "${tmp}" "${state}"
)

# --- wazuh ---
ws="${SOC_STATE_DIR}/state/wazuh.json"
if mcp_server_selected wazuh && [[ -f "${ws}" && "$(jq -r '.status' "${ws}")" == "deployed" ]]; then
  url="$(jq -r '.api_url // empty' "${ws}")"
  wazuh_user="$(jq -r '.api_credentials.user // empty' "${ws}")"
  pw="$(jq -r '.api_credentials.password // empty' "${ws}")"
  migrate=0
  if [[ -z "${wazuh_user}" || -z "${pw}" ]]; then
    wazuh_vmid="$(jq -r '.lxc.vmid // empty' "${ws}")"
    wazuh_deploy="$(dirname "${BASH_SOURCE[0]}")/../wazuh/deploy.sh"
    if [[ -z "${wazuh_vmid}" ]] ||
       ! pw="$(pct exec "${wazuh_vmid}" -- bash -s -- --read-api-password < "${wazuh_deploy}" 2>/dev/null)" ||
       [[ -z "${pw}" ]]; then
      log "could not recover Wazuh API credentials from the existing Wazuh LXC"
      exit 1
    fi
    wazuh_user=wazuh
    migrate=1
  fi

  # Authenticate from the MCP LXC. Pass the authorization header on stdin
  # and discard the response token after checking it.
  auth="$(printf '%s' "${wazuh_user}:${pw}" | base64 -w0)"
  if [[ -z "${url}" ]] || ! printf 'Authorization: Basic %s\n' "${auth}" |
    pct exec "${mcp_vmid}" -- curl -q --fail --silent --insecure --noproxy '*' \
      --connect-timeout 3 --max-time 8 --header @- --request POST \
      "${url%/}/security/user/authenticate" |
    jq -e '.error == 0 and ((.data.token // "") | length > 0)' >/dev/null 2>&1; then
    log "Wazuh API authentication failed from the MCP LXC"
    exit 1
  fi
  if (( migrate )); then
    printf '%s' "${pw}" | save_wazuh_api_credentials "${ws}" "${wazuh_user}"
  fi
  write_env wazuh "WAZUH_URL=${url}" "WAZUH_USER=${wazuh_user}" "WAZUH_PASSWORD=${pw}"
  unset auth pw
  log "wired wazuh-mcp"
fi

# --- thehive + cortex ---
ts="${SOC_STATE_DIR}/state/thehive-cortex.json"
if [[ -f "${ts}" ]] && [[ "$(jq -r '.status' "${ts}")" == "deployed" ]]; then
  thu="$(jq -r '.thehive.url' "${ts}")"
  thk="$(jq -r '.thehive.api_key' "${ts}")"
  write_env thehive "THEHIVE_URL=${thu}" "THEHIVE_API_KEY=${thk}"
  log "wired thehive-mcp"

  cxu="$(jq -r '.cortex.url' "${ts}")"
  cxk="$(jq -r '.cortex.api_key' "${ts}")"
  write_env cortex "CORTEX_URL=${cxu}" "CORTEX_API_KEY=${cxk}"
  log "wired cortex-mcp"
fi

# --- misp ---
ms="${SOC_STATE_DIR}/state/misp.json"
if [[ -f "${ms}" ]] && [[ "$(jq -r '.status' "${ms}")" == "deployed" ]]; then
  url="$(jq -r '.url' "${ms}")"
  key="$(jq -r '.api_key' "${ms}")"
  write_env misp "MISP_URL=${url}" "MISP_API_KEY=${key}"
  log "wired misp-mcp"
fi

# --- zeek + suricata (log-based) ---
zs="${SOC_STATE_DIR}/state/zeek-suricata.json"
if [[ -f "${zs}" ]] && [[ "$(jq -r '.status' "${zs}")" == "deployed" ]]; then
  # Note: zeek and suricata MCP servers run on the mcp LXC and read LOCAL log files.
  # They need a bind-mount or NFS to the zeek-suricata LXC's log dirs. For Plan 2,
  # we set the env path; Plan 3 wires the actual bind-mount.
  zlog="$(jq -r '.zeek.log_dir' "${zs}")"
  write_env zeek "ZEEK_LOG_DIR=${zlog}" "ZEEK_LOG_FORMAT=json"
  log "wired zeek-mcp (path-only; bind-mount in Plan 3)"

  evepath="$(jq -r '.suricata.eve_path' "${zs}")"
  write_env suricata "SURICATA_EVE_PATH=${evepath}"
  log "wired suricata-mcp (path-only; bind-mount in Plan 3)"
fi

# --- mitre (no peer; just confirm env exists) ---
write_env mitre "MITRE_DATA_DIR=/opt/soc-mcp/mitre-mcp/data"
log "wired mitre-mcp"

# Read provider credentials as literal assignments. Ignore other keys and
# malformed lines, and let a later assignment replace an earlier one.
wire_provider_env() {
  local server="$1" first_key="$2" second_key="$3"
  local file="/etc/soc-stack/${server}.env"
  mcp_server_selected "${server}" && [[ -f "${file}" ]] || return 0

  local line key value
  local -A values=()
  local -a assignments=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    [[ "${key}" == "${first_key}" || "${key}" == "${second_key}" ]] || continue
    value="${BASH_REMATCH[2]}"
    if [[ "${value}" == \'*\' || "${value}" == \"*\" ]]; then
      value="${value:1:-1}"
    fi
    values["${key}"]="${value}"
  done < "${file}"

  # EnvironmentFile double quotes preserve whitespace. Escape its special
  # characters so systemd reads the same value that was parsed from the provider file.
  for key in "${first_key}" "${second_key}"; do
    value="${values[${key}]-}"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    assignments+=("${key}=\"${value}\"")
  done
  write_env "${server}" "${assignments[@]}"
  log "wired ${server}-mcp from ${file}"
}

wire_provider_env rapid7 RAPID7_URL RAPID7_API_KEY
wire_provider_env sophos SOPHOS_CLIENT_ID SOPHOS_CLIENT_SECRET

log "mcp integration phase complete"
