#!/usr/bin/env bash
# scripts/components/zeek-suricata/integrate.sh
# Runs on Proxmox HOST. Wires: Suricata <- MISP rule feed, Zeek -> Wazuh agent.

set -euo pipefail

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"

log() { printf '[zs-integrate] %s\n' "$*"; }

ZS_STATE="${SOC_STATE_DIR}/state/zeek-suricata.json"
[[ -f "${ZS_STATE}" ]] || { log "zeek-suricata state missing, skipping"; exit 0; }
[[ "$(jq -r '.status' "${ZS_STATE}")" == "deployed" ]] || { log "not deployed, skipping"; exit 0; }

# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/../../lib/json-out.sh"

vmid="$(state_get zeek-suricata lxc.vmid)"
if [[ -z "${vmid}" ]]; then
  record_integration zeek-suricata degraded "Zeek and Suricata container ID is missing"
  exit 1
fi

# A failed link should leave the other link free to run.
wire_misp_feed() (
  local misp_url="$1" misp_key="$2"
  local configured=0
  if ! pct exec "${vmid}" -- test -f /etc/suricata/update.d/misp.conf 2>/dev/null; then
    log "wiring Suricata -> MISP rule feed"

    local tmp
    tmp="$(mktemp)" || return 1
    trap 'rm -f -- "${tmp}"' EXIT
    cat > "${tmp}" <<EOF || return 1
# S3 Stack: MISP threat intel rule feed
url = ${misp_url}/attributes/restSearch/returnFormat:snort/type:snort
secret-code = ${misp_key}
EOF
    pct exec "${vmid}" -- mkdir -p /etc/suricata/update.d || return 1
    pct push "${vmid}" "${tmp}" /etc/suricata/update.d/misp.conf --perms 0600 || return 1
    rm -f -- "${tmp}"
    trap - EXIT
    configured=1
  else
    pct exec "${vmid}" -- chmod 0600 /etc/suricata/update.d/misp.conf || return 1
  fi

  if (( configured )) || ! pct exec "${vmid}" -- test -f /etc/cron.d/s3-misp-rules 2>/dev/null; then
    pct exec "${vmid}" -- bash -c 'cat > /etc/cron.d/s3-misp-rules <<'"'"'CRON'"'"'
# S3 Stack: hourly MISP rule sync
0 * * * * root suricata-update && systemctl reload suricata
CRON' || return 1
    record_integration zeek-suricata integrated "Suricata MISP feed configured" misp-suricata-rule-feed
  else
    record_integration zeek-suricata skipped "Suricata MISP feed already configured" misp-suricata-rule-feed true
  fi
)

wire_wazuh_agent() {
  local wazuh_mgr="$1"
  # Read the literal pin from the standalone manager deploy script without sourcing it.
  local wazuh_version installed configured_mgr attempt
  wazuh_version="$(sed -nE 's/^readonly WAZUH_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' \
    "$(dirname "${BASH_SOURCE[0]}")/../wazuh/deploy.sh")"
  if [[ ! "${wazuh_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log "could not read the Wazuh manager version pin"
    return 1
  fi
  local agent_version="${wazuh_version}-1"
  installed="$(pct exec "${vmid}" -- dpkg-query -W -f='${db:Status-Status} ${Version}' wazuh-agent 2>/dev/null || true)"
  if [[ "${installed}" == 'installed '* && "${installed}" != "installed ${agent_version}" ]]; then
    log "Wazuh agent version mismatch: expected ${agent_version}, found ${installed#installed }"
    return 1
  fi

  if [[ "${installed}" != "installed ${agent_version}" ]]; then
    log "installing Wazuh agent ${agent_version} in zeek-suricata LXC"
    # shellcheck disable=SC2016
    if ! pct exec "${vmid}" -- bash -euo pipefail -c '
      curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH |
        gpg --batch --yes --dearmor -o /usr/share/keyrings/wazuh.gpg
      echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" > /etc/apt/sources.list.d/wazuh.list
      apt-get update -qq
      WAZUH_MANAGER="$1" DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "wazuh-agent=$2"
    ' bash "${wazuh_mgr}" "${agent_version}"; then
      log "Wazuh agent installation failed"
      return 1
    fi
  fi

  if ! pct exec "${vmid}" -- apt-mark hold wazuh-agent; then
    log "could not hold the Wazuh agent package"
    return 1
  fi
  # Wazuh allows multiple ossec_config blocks. Read the client server
  # addresses from all blocks and reject a different manager before starting.
  if ! configured_mgr="$(pct exec "${vmid}" -- python3 - /var/ossec/etc/ossec.conf <<'PYTHON'
import sys
from pathlib import Path
from xml.etree import ElementTree

config = Path(sys.argv[1]).read_text()
if config.startswith("<?xml"):
    config = config.split("?>", 1)[1]
root = ElementTree.fromstring(f"<config>{config}</config>")
addresses = dict.fromkeys(
    (node.text or "").strip() for node in root.findall("./ossec_config/client/server/address")
)
print(", ".join(addresses))
PYTHON
  )"; then
    log "could not read the Wazuh agent manager address (expected ${wazuh_mgr})"
    return 1
  fi
  if [[ "${configured_mgr}" != "${wazuh_mgr}" ]]; then
    log "Wazuh agent manager mismatch: expected ${wazuh_mgr}, found ${configured_mgr:-<missing>}"
    return 1
  fi

  if ! pct exec "${vmid}" -- systemctl enable --now wazuh-agent; then
    log "Wazuh agent failed to start"
    return 1
  fi

  if ! pct exec "${vmid}" -- grep -q '/opt/zeek/logs/current/conn.log' /var/ossec/etc/ossec.conf 2>/dev/null; then
    log "wiring Zeek logs into Wazuh agent ossec.conf"
    # shellcheck disable=SC2016
    pct exec "${vmid}" -- bash -c 'sed -i '\''/<\/ossec_config>/i\
  <localfile>\
    <log_format>json</log_format>\
    <location>/opt/zeek/logs/current/conn.log</location>\
  </localfile>\
  <localfile>\
    <log_format>json</log_format>\
    <location>/opt/zeek/logs/current/dns.log</location>\
  </localfile>\
  <localfile>\
    <log_format>json</log_format>\
    <location>/opt/zeek/logs/current/http.log</location>\
  </localfile>\
  <localfile>\
    <log_format>json</log_format>\
    <location>/opt/zeek/logs/current/ssl.log</location>\
  </localfile>\
  <localfile>\
    <log_format>json</log_format>\
    <location>/opt/zeek/logs/current/notice.log</location>\
  </localfile>'\'' /var/ossec/etc/ossec.conf' || return 1
    if ! pct exec "${vmid}" -- systemctl restart wazuh-agent; then
      log "Wazuh agent failed to restart after configuring Zeek logs"
      return 1
    fi
  fi

  # Enrollment and the first connection update can lag behind systemd startup.
  # The state file shows acknowledgement, but it does not identify the peer.
  # Agent traffic uses 1514/TCP. The saved endpoint is for enrollment on 1515.
  for ((attempt = 1; attempt <= 30; attempt++)); do
    if pct exec "${vmid}" -- /var/ossec/bin/wazuh-control status |
        grep -Fx 'wazuh-agentd is running...' >/dev/null &&
        pct exec "${vmid}" -- grep -Fxq "status='connected'" /var/ossec/var/run/wazuh-agentd.state &&
        pct exec "${vmid}" -- ss -Htnp state established dst "${wazuh_mgr}" and dport = :1514 |
        grep -F '("wazuh-agentd",' >/dev/null; then
      log "Zeek log forwarding configured and Wazuh agent connected"
      break
    fi
    if ((attempt == 30)); then
      log "Wazuh agent did not connect to the expected manager"
      return 1
    fi
    sleep 2
  done
}

if [[ "$(state_get misp status)" != deployed ]]; then
  record_integration zeek-suricata skipped "MISP is not deployed" misp-suricata-rule-feed
else
  misp_url="$(state_get misp url)"
  misp_key="$(state_get misp api_key)"
  if [[ -z "${misp_url}" || -z "${misp_key}" ]]; then
    record_integration zeek-suricata degraded "MISP connection settings are missing" misp-suricata-rule-feed
  elif ! wire_misp_feed "${misp_url}" "${misp_key}"; then
    record_integration zeek-suricata degraded "Could not configure the Suricata MISP feed" misp-suricata-rule-feed
  fi
fi

if [[ "$(state_get wazuh status)" != deployed ]]; then
  record_integration zeek-suricata skipped "Wazuh is not deployed" zeek-wazuh-agent-forward
else
  wazuh_ep="$(state_get wazuh agent_endpoint)"
  wazuh_mgr="${wazuh_ep%:*}"
  if [[ -z "${wazuh_mgr}" ]]; then
    record_integration zeek-suricata degraded "Wazuh agent endpoint is missing" zeek-wazuh-agent-forward
  elif wire_wazuh_agent "${wazuh_mgr}"; then
    record_integration zeek-suricata integrated "Wazuh agent connected and Zeek forwarding configured" zeek-wazuh-agent-forward
  else
    record_integration zeek-suricata degraded "Could not configure or verify Zeek forwarding to Wazuh" zeek-wazuh-agent-forward
  fi
fi

case "$(state_get zeek-suricata integration.status)" in
  integrated|skipped) exit 0 ;;
  *) exit 1 ;;
esac
