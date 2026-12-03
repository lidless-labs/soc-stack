#!/usr/bin/env bash
# scripts/lib/lxc.sh - LXC lifecycle helpers (idempotent)
# Requires: lib/logging.sh, pct on PATH

# lxc_exists <vmid>
# Returns 0 if `pct status <vmid>` succeeds, else non-zero.
lxc_exists() {
  pct status "$1" >/dev/null 2>&1
}

# lxc_running <vmid>
# Returns 0 if status reports "running", else non-zero.
lxc_running() {
  local out
  out="$(pct status "$1" 2>/dev/null)"
  [[ "${out}" == *"running"* ]]
}

# PVE generates meta.ctime when it creates a guest and exposes it read-only.
ci_guest_ctime() {
  sed -n 's/^meta:[[:space:]]*//p' <<< "$1" | tr ',' '\n' |
    sed -n 's/^ctime=\([1-9][0-9]*\)$/\1/p'
}

# lxc_create <vmid> <hostname> <template> [extra pct args...]
# Existing guests are handled by the caller after checking recorded ownership.
lxc_create() {
  local vmid="$1"; shift
  local hostname="$1"; shift
  local template="$1"; shift

  if lxc_exists "${vmid}"; then
    msg_error "LXC ${vmid} already exists. Refusing to create over it."
    return 1
  fi

  local tags="${SOC_LXC_OWNER_TAG:-}"
  if [[ -n "${SOC_CI_TAG:-}" ]]; then
    tags="${tags:+${tags};}${SOC_CI_TAG}"
  fi
  [[ -z "${tags}" ]] || set -- "$@" --tags "${tags}"
  pct create "${vmid}" "${template}" --hostname "${hostname}" "$@" || return

  [[ -n "${SOC_CI_TAG:-}" ]] || return 0
  local config ctime
  config="$(pct config "${vmid}")" || return 1
  ctime="$(ci_guest_ctime "${config}")" || return 1
  if [[ ! "${ctime}" =~ ^[1-9][0-9]+$ ]]; then
    printf 'Missing creation timestamp for CI LXC %s\n' "${vmid}" >&2
    return 1
  fi
  printf '%s %s %s\n' "${vmid}" "${ctime}" "${SOC_CI_TAG}" >> "${SOC_CI_VMIDS}"
}

# lxc_has_tag <vmid> <tag> [hostname]
# Checks for an exact tag and, if supplied, a matching configured hostname.
lxc_has_tag() {
  local config
  config="$(pct config "$1")" || return 1
  awk -v tag="$2" -v hostname="${3:-}" '
    /^hostname: / { configured_hostname = $2 }
    /^tags: / {
      sub(/^tags: /, "")
      count = split($0, tags, /[;,[:space:]]+/)
      for (i = 1; i <= count; i++) if (tags[i] == tag) found = 1
    }
    END { exit !(found && (hostname == "" || hostname == configured_hostname)) }
  ' <<< "${config}"
}

# lxc_start <vmid>
# Idempotent: no-op if already running.
lxc_start() {
  local vmid="$1"
  if lxc_running "${vmid}"; then
    return 0
  fi
  pct start "${vmid}"
}

# lxc_stop <vmid>
# Idempotent: no-op if already stopped.
lxc_stop() {
  local vmid="$1"
  if ! lxc_running "${vmid}"; then
    return 0
  fi
  pct stop "${vmid}"
}

# lxc_destroy <vmid>
# Stops then destroys. Idempotent.
lxc_destroy() {
  local vmid="$1"
  if ! lxc_exists "${vmid}"; then
    return 0
  fi
  lxc_stop "${vmid}" || true
  pct destroy "${vmid}"
}

# lxc_push_script <vmid> <local_path> <remote_path>
lxc_push_script() {
  local vmid="$1"
  local local_path="$2"
  local remote_path="$3"
  # Component scripts can share sibling *.lib.sh helpers inside the LXC.
  local helper
  for helper in "$(dirname "${local_path}")"/*.lib.sh; do
    [[ -f "${helper}" ]] || continue
    pct push "${vmid}" "${helper}" "$(dirname "${remote_path}")/$(basename "${helper}")" || return 1
  done
  pct push "${vmid}" "${local_path}" "${remote_path}" || return 1
  pct exec "${vmid}" -- chmod +x "${remote_path}"
}

# lxc_exec <vmid> -- <cmd...>
lxc_exec() {
  pct exec "$@"
}

# lxc_wait_network <vmid> [timeout_seconds]
# Polls for connectivity from inside the LXC. Default 240s timeout
# (up from 180s in v0.5.0 - on busy hosts DHCP can take > 3 minutes).
# After exhausting the primary loop, makes one final 30s grace probe with a
# longer per-attempt timeout to catch slow-DHCP-finally-completing.
# The grace probe only runs when timeout >= 60 to keep short-timeout
# unit tests fast.
lxc_wait_network() {
  local vmid="$1"
  local timeout="${2:-360}"
  local elapsed=0
  while (( elapsed < timeout )); do
    if pct exec "${vmid}" -- ping -c1 -W2 8.8.8.8 >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done

  # Final grace probe: 30s with a longer per-attempt timeout
  # Skip when timeout is small (unit test path) to avoid hanging tests.
  if (( timeout >= 60 )); then
    msg_warn "network wait approaching timeout for LXC ${vmid} after ${timeout}s; final 30s grace probe"
    local grace=0
    while (( grace < 30 )); do
      if pct exec "${vmid}" -- ping -c1 -W5 8.8.8.8 >/dev/null 2>&1; then
        msg_ok "LXC ${vmid} network came up during grace probe (${grace}s)"
        return 0
      fi
      sleep 5
      grace=$((grace + 5))
    done
  fi

  msg_error "network wait timed out for LXC ${vmid} after ${timeout}s + 30s grace"
  return 1
}

# lxc_ip <vmid>
# Prints the LXC's primary IP, or empty.
lxc_ip() {
  pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}'
}
