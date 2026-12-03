#!/usr/bin/env bash
# scripts/components/zeek-suricata/integrate.sh
# Runs on Proxmox HOST. Wires: Suricata <- MISP rule feed, Zeek -> Wazuh agent.

set -euo pipefail

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"

log() { printf '[zs-integrate] %s\n' "$*"; }

ZS_STATE="${SOC_STATE_DIR}/state/zeek-suricata.json"
[[ -f "${ZS_STATE}" ]] || { log "zeek-suricata state missing, skipping"; exit 0; }
[[ "$(jq -r '.status' "${ZS_STATE}")" == "deployed" ]] || { log "not deployed, skipping"; exit 0; }

vmid="$(jq -r '.lxc.vmid // empty' "${ZS_STATE}")"
[[ -n "${vmid}" ]] || { log "no VMID, skipping"; exit 0; }

# --- Suricata <- MISP rule feed ---
MISP_STATE="${SOC_STATE_DIR}/state/misp.json"
if [[ -f "${MISP_STATE}" ]] && [[ "$(jq -r '.status' "${MISP_STATE}")" == "deployed" ]]; then
  misp_url="$(jq -r '.url' "${MISP_STATE}")"
  misp_key="$(jq -r '.api_key' "${MISP_STATE}")"

  if ! pct exec "${vmid}" -- test -f /etc/suricata/update.d/misp.conf 2>/dev/null; then
    log "wiring Suricata -> MISP rule feed"

    tmp="$(mktemp)"
    trap 'rm -f -- "${tmp}"' EXIT
    cat > "${tmp}" <<EOF
# S3 Stack: MISP threat intel rule feed
url = ${misp_url}/attributes/restSearch/returnFormat:snort/type:snort
secret-code = ${misp_key}
EOF
    pct exec "${vmid}" -- mkdir -p /etc/suricata/update.d
    pct push "${vmid}" "${tmp}" /etc/suricata/update.d/misp.conf --perms 0600
    rm -f -- "${tmp}"
    trap - EXIT

    pct exec "${vmid}" -- bash -c 'cat > /etc/cron.d/s3-misp-rules <<'"'"'CRON'"'"'
# S3 Stack: hourly MISP rule sync
0 * * * * root suricata-update && systemctl reload suricata
CRON'

    log "Suricata MISP feed configured"
  else
    pct exec "${vmid}" -- chmod 0600 /etc/suricata/update.d/misp.conf
    log "Suricata MISP feed already configured, skipping"
  fi
fi

# --- Zeek -> Wazuh agent forward ---
WAZUH_STATE="${SOC_STATE_DIR}/state/wazuh.json"
if [[ -f "${WAZUH_STATE}" ]] && [[ "$(jq -r '.status' "${WAZUH_STATE}")" == "deployed" ]]; then
  wazuh_ep="$(jq -r '.agent_endpoint // empty' "${WAZUH_STATE}")"
  wazuh_mgr="${wazuh_ep%:*}"
  [[ -n "${wazuh_mgr}" ]] || { log "wazuh has no agent_endpoint, skipping zeek->wazuh"; exit 0; }

  # Read the literal pin from the standalone manager deploy script without sourcing it.
  wazuh_version="$(sed -nE 's/^readonly WAZUH_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' \
    "$(dirname "${BASH_SOURCE[0]}")/../wazuh/deploy.sh")"
  if [[ ! "${wazuh_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log "could not read the Wazuh manager version pin"
    exit 1
  fi
  agent_version="${wazuh_version}-1"
  installed="$(pct exec "${vmid}" -- dpkg-query -W -f='${db:Status-Status} ${Version}' wazuh-agent 2>/dev/null || true)"
  if [[ "${installed}" == 'installed '* && "${installed}" != "installed ${agent_version}" ]]; then
    log "Wazuh agent version mismatch: expected ${agent_version}, found ${installed#installed }"
    exit 1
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
      exit 1
    fi
  fi

  if ! pct exec "${vmid}" -- apt-mark hold wazuh-agent; then
    log "could not hold the Wazuh agent package"
    exit 1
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
    exit 1
  fi
  if [[ "${configured_mgr}" != "${wazuh_mgr}" ]]; then
    log "Wazuh agent manager mismatch: expected ${wazuh_mgr}, found ${configured_mgr:-<missing>}"
    exit 1
  fi

  if ! pct exec "${vmid}" -- systemctl enable --now wazuh-agent; then
    log "Wazuh agent failed to start"
    exit 1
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
  </localfile>'\'' /var/ossec/etc/ossec.conf'
    if ! pct exec "${vmid}" -- systemctl restart wazuh-agent; then
      log "Wazuh agent failed to restart after configuring Zeek logs"
      exit 1
    fi
  fi

  # Enrollment and the first connection update can lag behind systemd startup.
  for ((attempt = 1; attempt <= 30; attempt++)); do
    if pct exec "${vmid}" -- /var/ossec/bin/wazuh-control status |
        grep -Fx 'wazuh-agentd is running...' >/dev/null &&
        pct exec "${vmid}" -- grep -Fxq "status='connected'" /var/ossec/var/run/wazuh-agentd.state; then
      log "Zeek log forwarding configured and Wazuh agent connected"
      break
    fi
    if ((attempt == 30)); then
      log "Wazuh agent did not connect"
      exit 1
    fi
    sleep 2
  done
fi

log "zeek-suricata integration phase complete"
