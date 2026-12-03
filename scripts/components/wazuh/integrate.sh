#!/usr/bin/env bash
# scripts/components/wazuh/integrate.sh
# Runs on the Proxmox HOST after all components are deployed.
# Wires Wazuh alerts to a TheHive webhook.

set -euo pipefail

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"

log() { printf '[wazuh-integrate] %s\n' "$*"; }

WAZUH_STATE="${SOC_STATE_DIR}/state/wazuh.json"

if [[ ! -f "${WAZUH_STATE}" ]]; then
  log "wazuh state missing, skipping integration"
  exit 0
fi
wazuh_status="$(jq -r '.status // empty' "${WAZUH_STATE}")"
if [[ "${wazuh_status}" != "deployed" ]]; then
  log "wazuh status=${wazuh_status}, skipping"
  exit 0
fi
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/../../lib/json-out.sh"

wazuh_vmid="$(state_get wazuh lxc.vmid)"
if [[ -z "${wazuh_vmid}" ]]; then
  record_integration wazuh degraded "Wazuh container ID is missing" wazuh-thehive-webhook
  exit 1
fi
if [[ "$(state_get thehive-cortex status)" != deployed ]]; then
  record_integration wazuh skipped "TheHive is not deployed" wazuh-thehive-webhook
  exit 0
fi
thehive_url="$(state_get thehive-cortex thehive.url)"
thehive_key="$(state_get thehive-cortex thehive.api_key)"
if [[ -z "${thehive_url}" || -z "${thehive_key}" ]]; then
  record_integration wazuh degraded "TheHive connection settings are missing" wazuh-thehive-webhook
  exit 1
fi
# Both values are interpolated into a heredoc and a sed expression below;
# reject anything outside the charset our own deploys produce.
if [[ ! "${thehive_url}" =~ ^https?://[A-Za-z0-9_.:-]+(/[A-Za-z0-9_./-]*)?$ ]]; then
  record_integration wazuh degraded "TheHive URL has unexpected characters" wazuh-thehive-webhook
  exit 1
fi
if [[ ! "${thehive_key}" =~ ^[A-Za-z0-9_+=./-]+$ ]]; then
  record_integration wazuh degraded "TheHive API key has unexpected characters" wazuh-thehive-webhook
  exit 1
fi

log "configuring Wazuh -> TheHive webhook (vmid=${wazuh_vmid} -> ${thehive_url})"

apply_webhook() {
  if ! pct "$@"; then
    record_integration wazuh degraded "Could not configure the TheHive webhook" wazuh-thehive-webhook
    return 1
  fi
}

# Push the integration script into the Wazuh LXC
INTEG_PY="$(mktemp)"
tmp=""
trap 'rm -f -- "${INTEG_PY}"; if [[ -n "${tmp}" ]]; then rm -f -- "${tmp}"; fi' EXIT
cat > "${INTEG_PY}" <<PYEOF
#!/usr/bin/env python3
"""custom-thehive: forward Wazuh alerts to TheHive 5."""
import json, sys, urllib.request, urllib.error

THEHIVE_URL = "${thehive_url}"
THEHIVE_API_KEY = "${thehive_key}"

def main():
    alert_file = sys.argv[1]
    with open(alert_file) as f:
        alert = json.load(f)
    severity_map = {1: 1, 2: 1, 3: 1, 4: 1, 5: 2, 6: 2, 7: 2, 8: 2, 9: 3, 10: 3, 11: 3, 12: 4, 13: 4, 14: 4, 15: 4}
    level = int(alert.get("rule", {}).get("level", 3))
    sev = severity_map.get(level, 2)
    payload = {
        "type": "wazuh",
        "source": "Wazuh SIEM",
        "sourceRef": str(alert.get("id", "unknown")),
        "title": alert.get("rule", {}).get("description", "Wazuh Alert"),
        "description": json.dumps(alert, indent=2),
        "severity": sev,
        "tlp": 2,
        "tags": ["wazuh", "s3-stack"]
    }
    data = json.dumps(payload).encode()
    req = urllib.request.Request(
        f"{THEHIVE_URL}/api/v1/alert",
        data=data,
        method="POST",
        headers={
            "Authorization": f"Bearer {THEHIVE_API_KEY}",
            "Content-Type": "application/json",
        },
    )
    try:
        urllib.request.urlopen(req, timeout=10)
    except urllib.error.HTTPError as e:
        # Treat 4xx/5xx as soft failures so Wazuh doesn't retry-storm
        print(f"thehive webhook returned {e.code}", file=sys.stderr)

if __name__ == "__main__":
    main()
PYEOF
apply_webhook push "${wazuh_vmid}" "${INTEG_PY}" /var/ossec/integrations/custom-thehive.py --perms 0600
apply_webhook exec "${wazuh_vmid}" -- chown root:wazuh /var/ossec/integrations/custom-thehive.py
apply_webhook exec "${wazuh_vmid}" -- chmod 750 /var/ossec/integrations/custom-thehive.py

# Insert <integration> block into ossec.conf (idempotent)
if ! pct exec "${wazuh_vmid}" -- grep -q "custom-thehive" /var/ossec/etc/ossec.conf; then
  apply_webhook exec "${wazuh_vmid}" -- bash -c "sed -i '/<\/ossec_config>/i\\
  <integration>\\
    <name>custom-thehive</name>\\
    <hook_url>${thehive_url}</hook_url>\\
    <level>8</level>\\
    <alert_format>json</alert_format>\\
  </integration>' /var/ossec/etc/ossec.conf"
  apply_webhook exec "${wazuh_vmid}" -- systemctl restart wazuh-manager
fi
rm -f "${INTEG_PY}"

# Mark integration in state
state_set_file="${SOC_STATE_DIR}/state/wazuh.json"
if command -v jq >/dev/null 2>&1; then
  tmp="$(mktemp "${state_set_file}.XXXXXX")"
  jq '.integrations = ((.integrations // []) + [{to: "thehive-cortex", type: "webhook", status: "configured"}] | unique_by(.to + .type))' "${state_set_file}" > "${tmp}"
  mv -fT -- "${tmp}" "${state_set_file}"
fi

log "Wazuh -> TheHive webhook configured"
record_integration wazuh integrated "TheHive webhook configured" wazuh-thehive-webhook
