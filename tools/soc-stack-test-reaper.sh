#!/usr/bin/env bash
# Runs every 15 minutes. Reap only CI-tagged LXCs with stale configurations.
set -euo pipefail

CI_ROOT=/var/lib/soc-stack-ci
LOG=/var/log/soc-stack-test-reaper.log
MAX_AGE_MIN=90

# shellcheck source=tests/integration/destroy-test-env.sh
source "${CI_ROOT}/destroy-test-env.sh"
exec 9>"${CI_ROOT}/cleanup.lock"
if flock -n -E 75 9; then
  :
else
  lock_status=$?
  # An active CI run holds the lock. The next cron tick can retry.
  [[ "${lock_status}" -ne 75 ]] || exit 0
  exit "${lock_status}"
fi

now="$(date +%s)"
threshold=$((now - MAX_AGE_MIN * 60))
listing="$(pct list | awk 'NR>1 {print $1}')"
failed=0
while IFS= read -r vmid; do
  [[ "${vmid}" =~ ^[1-9][0-9]{2,8}$ ]] || continue
  if ! config="$(pct config "${vmid}")"; then
    failed=1
    continue
  fi
  tags="$(ci_tags "${config}")"
  marker="$(grep -m1 -Ex 'soc-stack-ci-(gh-[0-9]{1,20}-[0-9]{1,10}|local-[0-9a-f]{32})-(all|wazuh|thehive-cortex|misp|zeek-suricata|dashboards|mcp)' <<< "${tags}")" || continue
  if ! mtime="$(stat -c %Y "/etc/pve/lxc/${vmid}.conf")"; then
    failed=1
    continue
  fi
  if (( mtime < threshold )); then
    ci_destroy_owned "${vmid}" "${marker}" >> "${LOG}" || failed=1
  fi
done <<< "${listing}"
exit "${failed}"
