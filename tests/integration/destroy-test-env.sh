#!/usr/bin/env bash
# Destroy recorded CI guests still carrying the run's ownership tag.
set -euo pipefail

ci_tags() {
  # Proxmox prints a semicolon-separated tags field.
  sed -n 's/^tags:[[:space:]]*//p' <<< "$1" | tr ';' '\n'
}

ci_destroy_owned() {
  local vmid="$1" marker="$2" config status
  config="$(pct config "${vmid}")" || return 1
  if ! ci_tags "${config}" | grep -Fx -- "${marker}" >/dev/null; then
    printf 'Skipping LXC %s because its ownership tag does not match\n' "${vmid}" >&2
    return 0
  fi

  status="$(pct status "${vmid}")" || return 1
  case "${status}" in
    'status: stopped') ;;
    'status: running') pct stop "${vmid}" || return 1 ;;
    *) printf 'Unexpected status for LXC %s\n' "${vmid}" >&2; return 1 ;;
  esac

  config="$(pct config "${vmid}")" || return 1
  if ! ci_tags "${config}" | grep -Fx -- "${marker}" >/dev/null; then
    printf 'Ownership tag changed for LXC %s\n' "${vmid}" >&2
    return 1
  fi
  pct destroy "${vmid}" || return 1
  printf '[%s] Destroyed CI LXC %s\n' "$(date -u +%FT%TZ)" "${vmid}"
}

cleanup_run() {
  local work_dir="${1:?missing run directory}" marker="${2:?missing ownership tag}"
  local listing vmid failed=0
  [[ -s "${work_dir}/vmids" ]] || return 0
  listing="$(pct list | awk 'NR>1 {print $1}')" || return 1
  while IFS= read -r vmid || [[ -n "${vmid}" ]]; do
    if [[ ! "${vmid}" =~ ^[1-9][0-9]{2,8}$ ]]; then
      echo 'Invalid entry in CI VMID ledger' >&2
      failed=1
      continue
    fi
    # A previous teardown or the reaper may already have removed this guest.
    if grep -Fx -- "${vmid}" <<< "${listing}" >/dev/null; then
      ci_destroy_owned "${vmid}" "${marker}" || failed=1
    fi
  done < "${work_dir}/vmids"
  return "${failed}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cleanup_run "$@"
fi
