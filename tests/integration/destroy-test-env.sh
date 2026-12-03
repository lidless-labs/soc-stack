#!/usr/bin/env bash
# Destroy recorded CI guests whose tag and creation timestamp still match.
set -euo pipefail

# Installed beside this script by setup-ci-runner.sh.
# shellcheck source=scripts/lib/lxc.sh
source "$(dirname "${BASH_SOURCE[0]}")/lxc.sh"

ci_tags() {
  # Proxmox prints a semicolon-separated tags field.
  sed -n 's/^tags:[[:space:]]*//p' <<< "$1" | tr ';' '\n'
}

ci_guest_matches() {
  local config="$1" marker="$2" ctime="$3" actual_ctime
  actual_ctime="$(ci_guest_ctime "${config}")" || return 1
  [[ "${actual_ctime}" == "${ctime}" ]] &&
    ci_tags "${config}" | grep -Fx -- "${marker}" >/dev/null
}

ci_destroy_owned() {
  local vmid="$1" marker="$2" ctime="$3" threshold="${4:-}" config status mtime
  config="$(pct config "${vmid}")" || return 1
  if ! ci_guest_matches "${config}" "${marker}" "${ctime}"; then
    printf 'Skipping LXC %s because its creation record does not match\n' "${vmid}" >&2
    return 0
  fi

  if [[ -n "${threshold}" ]]; then
    mtime="$(stat -c %Y "/etc/pve/lxc/${vmid}.conf")" || return 1
    (( mtime < threshold )) || return 0
  fi

  status="$(pct status "${vmid}")" || return 1
  case "${status}" in
    'status: stopped') ;;
    'status: running') pct stop "${vmid}" || return 1 ;;
    *) printf 'Unexpected status for LXC %s\n' "${vmid}" >&2; return 1 ;;
  esac

  config="$(pct config "${vmid}")" || return 1
  if ! ci_guest_matches "${config}" "${marker}" "${ctime}"; then
    printf 'Ownership changed for LXC %s\n' "${vmid}" >&2
    return 1
  fi
  pct destroy "${vmid}" || return 1
  printf '[%s] Destroyed CI LXC %s\n' "$(date -u +%FT%TZ)" "${vmid}"
}

cleanup_run() {
  local work_dir="${1:?missing run directory}" marker="${2:?missing ownership tag}"
  local threshold="${3:-}" listing vmid ctime tag extra failed=0
  [[ -s "${work_dir}/vmids" ]] || return 0
  listing="$(pct list | awk 'NR>1 {print $1}')" || return 1
  while read -r vmid ctime tag extra || [[ -n "${vmid}" ]]; do
    if [[ ! "${vmid}" =~ ^[1-9][0-9]{2,8}$ || ! "${ctime}" =~ ^[1-9][0-9]+$ ||
          "${tag}" != "${marker}" || -n "${extra}" ]]; then
      echo 'Invalid entry in CI VMID ledger' >&2
      failed=1
      continue
    fi
    # A previous teardown or the reaper may already have removed this guest.
    if grep -Fx -- "${vmid}" <<< "${listing}" >/dev/null; then
      ci_destroy_owned "${vmid}" "${marker}" "${ctime}" "${threshold}" || failed=1
    fi
  done < "${work_dir}/vmids"
  return "${failed}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cleanup_run "$@"
fi
