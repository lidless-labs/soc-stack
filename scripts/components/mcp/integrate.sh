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
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/../../lib/json-out.sh"

mcp_vmid="$(jq -r '.lxc.vmid // empty' "${MCP_STATE}")"
if [[ -z "${mcp_vmid}" ]]; then
  record_integration mcp degraded "MCP container ID is missing"
  exit 1
fi

write_env() (
  local server="$1"; shift
  # remaining args are KEY=value pairs
  local env_file="/etc/soc-mcp/${server}.env"
  local tmp
  umask 0077
  tmp="$(mktemp)" || return 1
  trap 'rm -f -- "${tmp}" "${tmp}.new"' EXIT
  pct exec "${mcp_vmid}" -- cat "${env_file}" > "${tmp}" 2>/dev/null || true
  # Rebuild line-by-line instead of sed: credential values must never be
  # interpolated into a sed expression (delimiters/backrefs corrupt the file).
  local kv key
  for kv in "$@"; do
    key="${kv%%=*}"
    if grep -q "^${key}=" "${tmp}"; then
      grep -v "^${key}=" "${tmp}" > "${tmp}.new" || [[ $? -eq 1 ]] || return 1
      mv -- "${tmp}.new" "${tmp}" || return 1
    fi
    printf '%s\n' "${kv}" >> "${tmp}" || return 1
  done
  pct push "${mcp_vmid}" "${tmp}" "${env_file}" --perms 0600 || return 1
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

record_mcp() {
  record_integration mcp "$2" "$3" "$1-mcp"
}

wire_env() {
  local server="$1"; shift
  if write_env "${server}" "$@"; then
    log "wired ${server}-mcp"
    record_mcp "${server}" integrated "MCP server environment configured"
  else
    record_mcp "${server}" degraded "Could not apply the MCP server environment"
  fi
}

wire_wazuh() {
  local ws url wazuh_user pw migrate wazuh_vmid wazuh_deploy auth
  ws="$(state_file wazuh)"
  if [[ "$(state_get wazuh status)" != deployed ]]; then
    record_mcp wazuh skipped "Wazuh is not deployed"
    return
  fi
  url="$(state_get wazuh api_url)"
  if [[ -z "${url}" ]]; then
    record_mcp wazuh degraded "Wazuh API endpoint is missing"
    return
  fi
  wazuh_user="$(state_get wazuh api_credentials.user)"
  pw="$(state_get wazuh api_credentials.password)"
  migrate=0
  if [[ -z "${wazuh_user}" || -z "${pw}" ]]; then
    wazuh_vmid="$(jq -r '.lxc.vmid // empty' "${ws}")"
    wazuh_deploy="$(dirname "${BASH_SOURCE[0]}")/../wazuh/deploy.sh"
    if [[ -z "${wazuh_vmid}" ]] ||
       ! pw="$(pct exec "${wazuh_vmid}" -- bash -s -- --read-api-password < "${wazuh_deploy}" 2>/dev/null)" ||
       [[ -z "${pw}" ]]; then
      log "could not recover Wazuh API credentials from the existing Wazuh LXC"
      record_mcp wazuh degraded "Wazuh API credentials are unavailable"
      return
    fi
    wazuh_user=wazuh
    migrate=1
  fi

  # Authenticate from the MCP LXC. Pass the authorization header on stdin
  # and discard the response token after checking it.
  auth="$(printf '%s' "${wazuh_user}:${pw}" | base64 -w0)"
  if ! printf 'Authorization: Basic %s\n' "${auth}" |
    pct exec "${mcp_vmid}" -- curl -q --fail --silent --insecure --noproxy '*' \
      --connect-timeout 3 --max-time 8 --header @- --request POST \
      "${url%/}/security/user/authenticate" |
    jq -e '.error == 0 and ((.data.token // "") | length > 0)' >/dev/null 2>&1; then
    log "Wazuh API authentication failed from the MCP LXC"
    record_mcp wazuh degraded "Wazuh API authentication failed from the MCP LXC"
    return
  fi
  if (( migrate )); then
    printf '%s' "${pw}" | save_wazuh_api_credentials "${ws}" "${wazuh_user}"
  fi
  wire_env wazuh "WAZUH_URL=${url}" "WAZUH_USER=${wazuh_user}" "WAZUH_PASSWORD=${pw}"
}

wire_api_peer() {
  local server="$1" peer="$2" label="$3" url_key="$4" credential_key="$5"
  local prefix="${server^^}" url key
  if [[ "$(state_get "${peer}" status)" != deployed ]]; then
    record_mcp "${server}" skipped "${label} is not deployed"
    return
  fi
  url="$(state_get "${peer}" "${url_key}")"
  key="$(state_get "${peer}" "${credential_key}")"
  if [[ -z "${url}" || -z "${key}" ]]; then
    record_mcp "${server}" degraded "${label} connection settings are missing"
    return
  fi
  wire_env "${server}" "${prefix}_URL=${url}" "${prefix}_API_KEY=${key}"
}

wire_log_peer() {
  local server="$1" path_key="$2" flag="$3" var="$4"; shift 4
  local path
  if [[ "$(state_get zeek-suricata status)" != deployed ]]; then
    record_mcp "${server}" skipped "Zeek and Suricata are not deployed"
    return
  fi
  path="$(state_get zeek-suricata "${path_key}")"
  if [[ -z "${path}" ]] ||
     ! pct exec "${mcp_vmid}" -- test "${flag}" "${path}" ||
     ! pct exec "${mcp_vmid}" -- test -r "${path}"; then
    record_mcp "${server}" skipped "Run the Zeek and Suricata MCP servers beside their logs; see README"
    return
  fi
  wire_env "${server}" "${var}=${path}" "$@"
}

# Read provider credentials as literal assignments. Ignore other keys and
# malformed lines, and let a later assignment replace an earlier one.
wire_provider_env() {
  local server="$1" first_key="$2" second_key="$3"
  local file="/etc/soc-stack/${server}.env"
  local line key value
  local -A values=()
  local -a assignments=() missing=()
  if [[ -f "${file}" && -r "${file}" ]]; then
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
  fi

  # EnvironmentFile double quotes preserve whitespace. Escape its special
  # characters so systemd reads the same value that was parsed from the provider file.
  for key in "${first_key}" "${second_key}"; do
    value="${values[${key}]-}"
    if [[ "${value}" != *[![:space:]]* ]]; then
      missing+=("${key}")
      continue
    fi
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    assignments+=("${key}=\"${value}\"")
  done
  if (( ${#missing[@]} )); then
    record_mcp "${server}" degraded "Missing required provider settings (${missing[*]})"
    return
  fi
  wire_env "${server}" "${assignments[@]}"
}

for server in "${MCP_SERVERS[@]}"; do
  case "${server}" in
    wazuh) wire_wazuh ;;
    thehive) wire_api_peer thehive thehive-cortex TheHive thehive.url thehive.api_key ;;
    cortex) wire_api_peer cortex thehive-cortex Cortex cortex.url cortex.api_key ;;
    misp) wire_api_peer misp misp MISP url api_key ;;
    zeek) wire_log_peer zeek zeek.log_dir -d ZEEK_LOG_DIR "ZEEK_LOG_FORMAT=json" ;;
    suricata) wire_log_peer suricata suricata.eve_path -f SURICATA_EVE_PATH ;;
    mitre) wire_env mitre "MITRE_DATA_DIR=/opt/soc-mcp/mitre-mcp/data" ;;
    rapid7) wire_provider_env rapid7 RAPID7_URL RAPID7_API_KEY ;;
    sophos) wire_provider_env sophos SOPHOS_CLIENT_ID SOPHOS_CLIENT_SECRET ;;
  esac
done

case "$(state_get mcp integration.status)" in
  integrated|skipped) exit 0 ;;
  *) exit 1 ;;
esac
