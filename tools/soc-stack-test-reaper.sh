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
failed=0
for work_dir in "${CI_ROOT}"/soc-stack-ci-*; do
  [[ -d "${work_dir}" ]] || continue
  marker="${work_dir##*/}"
  cleanup_run "${work_dir}" "${marker}" "${threshold}" >> "${LOG}" || failed=1
done
exit "${failed}"
