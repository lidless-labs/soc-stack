#!/usr/bin/env bash
# scripts/components/dashboards/integrate.sh
# Runs on the Proxmox HOST. Wires: Zeek log directory -> Dashboards LXC bind-mount
# so Vervet can read live Zeek logs.

set -euo pipefail

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"

log() { printf '[dash-integrate] %s\n' "$*"; }

DASH_STATE="${SOC_STATE_DIR}/state/dashboards.json"
[[ -f "${DASH_STATE}" ]] || { log "dashboards state missing, skipping"; exit 0; }
[[ "$(jq -r '.status' "${DASH_STATE}")" == "deployed" ]] || { log "not deployed, skipping"; exit 0; }

# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/../../lib/json-out.sh"

finish_integration() {
  local status="$1" reason="$2"
  log "${reason}"
  record_integration dashboards "${status}" "${reason}" zeek-logs-to-dashboards
  if [[ "${status}" == degraded ]]; then
    exit 1
  fi
  exit 0
}

dash_vmid="$(jq -r '.lxc.vmid // empty' "${DASH_STATE}")"
[[ -n "${dash_vmid}" ]] || finish_integration degraded "Dashboards container ID is missing"

# Check if zeek-suricata state is available and deployed
ZS_STATE="${SOC_STATE_DIR}/state/zeek-suricata.json"
if [[ ! -f "${ZS_STATE}" ]] || [[ "$(jq -r '.status' "${ZS_STATE}")" != "deployed" ]]; then
  finish_integration skipped "Zeek is not deployed"
fi

zeek_vmid="$(jq -r '.lxc.vmid // empty' "${ZS_STATE}")"
if [[ -z "${zeek_vmid}" ]]; then
  finish_integration degraded "Zeek container ID is missing"
fi

ZEEK_LOG_SOURCE="/var/lib/lxc/${zeek_vmid}/rootfs/opt/zeek/logs"
ZEEK_LOG_MOUNT="/opt/s3-dashboards/zeek-logs"

# Check the source and target before accepting an occupied mount slot.
if ! config="$(pct config "${dash_vmid}" 2>/dev/null)"; then
  finish_integration degraded "Could not read the dashboards mount configuration"
fi
mount="$(sed -n 's/^mp0:[[:space:]]*//p' <<< "${config}")"
if [[ -n "${mount}" ]]; then
  if [[ "${mount%%,*}" == "${ZEEK_LOG_SOURCE}" && ",${mount}," == *",mp=${ZEEK_LOG_MOUNT},"* ]]; then
    finish_integration skipped "Zeek log bind mount already configured"
  fi
  finish_integration degraded "Dashboards mp0 does not match the Zeek log mount"
fi

# Confirm the source path exists on the host before trying to bind-mount.
# On Proxmox VE 9 with LVM-thin, LXC rootfs is not exposed at /var/lib/lxc/<vmid>/rootfs.
if [[ ! -d "${ZEEK_LOG_SOURCE}" ]]; then
  finish_integration degraded "Zeek log source is unavailable on the host"
fi

log "configuring read-only Zeek log bind-mount from LXC ${zeek_vmid} to LXC ${dash_vmid}"
if ! pct set "${dash_vmid}" -mp0 "${ZEEK_LOG_SOURCE},mp=${ZEEK_LOG_MOUNT},ro=1" 2>/dev/null; then
  finish_integration degraded "Could not configure the Zeek log bind mount"
fi

finish_integration integrated "Zeek log bind mount configured"
