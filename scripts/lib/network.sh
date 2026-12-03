#!/usr/bin/env bash
# scripts/lib/network.sh - VMID + IP allocation, bridge validation
# Requires: lib/logging.sh, pct, qm, ip available on PATH

# next_vmid <start>
# Returns the lowest unused VMID >= start, considering both LXC (pct) and VM (qm).
next_vmid() {
  local candidate="$1" containers vms id
  containers="$(pct list)" || { msg_error "could not list Proxmox containers"; return 1; }
  vms="$(qm list)" || { msg_error "could not list Proxmox VMs"; return 1; }

  local -A used=()
  while read -r id _; do
    [[ "${id}" =~ ^[0-9]+$ ]] && used["${id}"]=1
  done <<< "${containers}"$'\n'"${vms}"

  while [[ -n "${used[${candidate}]:-}" ]]; do
    candidate=$((candidate + 1))
  done
  printf '%s\n' "${candidate}"
}

# allocate_ip <base_cidr> <index> [gateway]
# Check that the block from base through index contains only usable hosts.
# When supplied, the gateway must be a usable host outside that block.
allocate_ip() {
  python3 - "$@" <<'PYTHON'
from ipaddress import IPv4Address, IPv4Interface
import re
import sys

cidr, offset = sys.argv[1:3]
try:
    if not re.fullmatch(r"[0-9.]+/[0-9]{1,2}", cidr):
        raise ValueError
    base = IPv4Interface(cidr)
    network = base.network
    last = base.ip + int(offset)
    if not network.network_address < base.ip <= last < network.broadcast_address:
        raise ValueError
except ValueError:
    sys.exit("invalid ip range: use IPv4 CIDR with enough usable host addresses for all component offsets")

if len(sys.argv) == 4:
    try:
        gateway = IPv4Address(sys.argv[3])
    except ValueError:
        sys.exit("invalid gateway: expected an IPv4 address")
    if not network.network_address < gateway < network.broadcast_address:
        sys.exit("invalid gateway: expected a usable host in the static subnet")
    if base.ip <= gateway <= last:
        sys.exit("invalid gateway: address overlaps the component block")

print(f"{last}/{network.prefixlen}")
PYTHON
}

# validate_bridge <name>
# Require a Linux bridge with this exact Proxmox-compatible interface name.
validate_bridge() {
  local bridge="$1" links
  [[ "${bridge}" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || return 1
  case "${bridge}" in
    .|..|lo|dev|down|group|master|nomaster|novf|type|up|vrf) return 1 ;;
  esac

  links="$(ip -j -d link show dev "${bridge}")" || return 1
  jq -e --arg name "${bridge}" '
    length == 1 and .[0].ifname == $name and .[0].linkinfo.info_kind == "bridge"
  ' <<< "${links}" >/dev/null
}
