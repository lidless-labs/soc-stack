#!/usr/bin/env bash
# Deploy and assert the requested integration target on the CI test host.
set -euo pipefail

ci_request() {
  local action="$1" target="${2:?usage: $0 <component>|all}"
  local workspace run_key revision
  [[ "${target}" != --all ]] || target=all
  case "${target}" in
    all|wazuh|thehive-cortex|misp|zeek-suricata|dashboards|mcp) ;;
    *) echo "invalid integration target" >&2; return 64 ;;
  esac

  if [[ -n "${GITHUB_RUN_ID:-}${GITHUB_RUN_ATTEMPT:-}" ]]; then
    if [[ ! "${GITHUB_RUN_ID:-}" =~ ^[0-9]{1,20}$ || ! "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]{1,10}$ ]]; then
      echo "invalid GitHub run ID or attempt" >&2
      return 64
    fi
    run_key="gh-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  else
    # Local boot and teardown share a key for this user, machine and checkout.
    workspace="$(cd "${GITHUB_WORKSPACE:-$(dirname "${BASH_SOURCE[0]}")/../../..}" && pwd -P)"
    run_key="$(printf '%s\0' "${HOSTNAME}" "${UID}" "${workspace}" | sha256sum)"
    run_key="local-${run_key:0:32}"
  fi

  if [[ "${action}" == boot ]]; then
    revision="$(git -C "${GITHUB_WORKSPACE:-${workspace:-.}}" rev-parse HEAD)"
    [[ "${revision}" =~ ^[0-9a-f]{40}$ ]] || return 64
    # shellcheck disable=SC2029 # Only validated arguments expand on the client.
    ssh "${PROXMOX_HOST:-gh-runner@proxmox}" "sudo -n /usr/local/sbin/soc-stack-ci-host boot ${target} ${run_key} ${revision}" || return "$?"
    # shellcheck disable=SC2029 # Same validated target and run key as boot.
    ssh "${PROXMOX_HOST:-gh-runner@proxmox}" "sudo -n /usr/local/sbin/soc-stack-ci-host assert ${target} ${run_key}"
  else
    # shellcheck disable=SC2029 # Only validated arguments expand on the client.
    ssh "${PROXMOX_HOST:-gh-runner@proxmox}" "sudo -n /usr/local/sbin/soc-stack-ci-host teardown ${target} ${run_key}"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ci_request boot "${1:-}"
fi
