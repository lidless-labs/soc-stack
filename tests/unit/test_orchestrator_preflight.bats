#!/usr/bin/env bats

load helpers/load.bash

setup() {
  source "${REPO_ROOT}/scripts/install.sh"
  export _SOC_EUID=0
  STORAGE_HEADER='Name Type Status Total (KiB) Used (KiB) Available (KiB) %'
  ROOTDIR_STATUS="${STORAGE_HEADER}"$'\n\tpool-offline    zfspool    inactive  0  0  0  0%\n\n  pool-zfs\tzfspool\tactive\t100\t0\t100\t0%\npool-second zfspool active 100 0 100 0%'
  AVAILABLE_BRIDGE=vmbr0
  MANIFEST_FILE="${BATS_TEST_TMPDIR}/manifest.json"
  TEMPLATE_CALLS="${BATS_TEST_TMPDIR}/template-calls"
  STORAGE_CALLS="${BATS_TEST_TMPDIR}/storage-calls"
}

pveversion() { printf '%s\n' 'pve-manager/8.4.1/mock'; }

ip() {
  case "$*" in
    "link show ${AVAILABLE_BRIDGE}"|'link show up'|'link show lo'|'link show eth0') return 0 ;;
    "-j -d link show dev ${AVAILABLE_BRIDGE}")
      jq -n --arg name "${AVAILABLE_BRIDGE}" '[{ifname:$name, linkinfo:{info_kind:"bridge"}}]'
      ;;
    '-j -d link show dev eth0') printf '%s\n' '[{"ifname":"eth0","link_type":"ether"}]' ;;
    '-j -d link show dev lo') printf '%s\n' '[{"ifname":"lo","link_type":"loopback"}]' ;;
    *) return 1 ;;
  esac
}

pvesm() {
  printf '%s\n' "$*" >> "${STORAGE_CALLS}"
  case "$*" in
    'status --content rootdir') printf '%s\n' "${ROOTDIR_STATUS}" ;;
    status)
      printf '%s\n' "${STORAGE_HEADER}" 'template-only dir active 100 0 100 0' "${ROOTDIR_STATUS#*$'\n'}"
      ;;
    *) return 1 ;;
  esac
  return "${STORAGE_STATUS_EXIT:-0}"
}

pct() {
  case "$1" in
    list) printf '%s\n' 'VMID Status Lock Name' ;;
    status) return 1 ;;
    *) return 90 ;;
  esac
}

pveam() {
  printf '%s\n' "$*" >> "${TEMPLATE_CALLS}"
  case "$*" in
    'list local')
      [[ "${TEMPLATE_AVAILABLE:-1}" == 1 ]] || return 0
      printf '%s\n' 'local:vztmpl/ubuntu-22.04-standard_22.04-1_amd64.tar.zst'
      ;;
    list\ *) return 1 ;;
    *) return 1 ;;
  esac
}

run_install() {
  main --components wazuh --non-interactive --no-integrate --vmid-start 7000 \
    --state-dir "${BATS_TEST_TMPDIR}/install" --log-file "${BATS_TEST_TMPDIR}/install.log" \
    --json-out "${BATS_TEST_TMPDIR}/result.json" --mcp-config-out "${BATS_TEST_TMPDIR}/mcp.json" \
    --navigator-out "" "$@"
}

write_manifest() {
  jq -n --arg bridge "$1" --arg storage "$2" \
    '{components:["wazuh"], preset:"minimal", network:{bridge:$bridge, storage:$storage}}' > "${MANIFEST_FILE}"
}

@test "dry run on ZFS selects the first active rootdir pool for the manifest and deployment plan" {
  run run_install --dry-run
  assert_success
  assert_line --partial '"storage": "pool-zfs"'
  assert_line --partial '--rootfs pool-zfs:'
  [[ "$(head -n 1 "${TEMPLATE_CALLS}")" == 'list pool-zfs' ]]
}

@test "no active rootdir storage exits preflight before template resolution" {
  ROOTDIR_STATUS="${STORAGE_HEADER}"$'\npool-offline zfspool inactive 0 0 0 0%'
  TEMPLATE_AVAILABLE=0
  run run_install
  assert_failure 1
  assert_line --partial 'no active storage supporting rootdir'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "failed storage query cannot select a pool from partial output" {
  STORAGE_STATUS_EXIT=1
  run run_install --dry-run
  assert_failure 1
  assert_line --partial 'could not query Proxmox storage'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "manifest-only bridge works when the default bridge is absent" {
  AVAILABLE_BRIDGE=vmbr5
  write_manifest vmbr5 pool-zfs
  run run_install --manifest "${MANIFEST_FILE}" --dry-run
  assert_success
  assert_line --partial 'name=eth0,bridge=vmbr5'
}

@test "unknown manifest storage exits preflight before template resolution" {
  write_manifest vmbr0 missing-pool
  run run_install --manifest "${MANIFEST_FILE}" --dry-run
  assert_failure 1
  assert_line --partial 'storage missing-pool'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "manifest storage that only supports templates fails preflight" {
  write_manifest vmbr0 template-only
  run run_install --manifest "${MANIFEST_FILE}" --dry-run
  assert_failure 1
  assert_line --partial 'storage template-only'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "explicit storage overrides the manifest and is checked for active rootdir support" {
  write_manifest vmbr0 missing-pool
  run run_install --manifest "${MANIFEST_FILE}" --storage pool-second --dry-run
  assert_success
  assert_line --partial '--rootfs pool-second:'
  [[ "$(cat "${STORAGE_CALLS}")" == 'status --content rootdir' ]]
}


@test "preflight rejects an ip link filter as a bridge name" {
  run run_install --bridge up --dry-run
  assert_failure 1
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects the loopback interface as a bridge" {
  run run_install --bridge lo --dry-run
  assert_failure 1
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects a non-bridge Ethernet interface" {
  run run_install --bridge eth0 --dry-run
  assert_failure 1
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects an interface name absent from the host" {
  run run_install --bridge vmbr-missing --dry-run
  assert_failure 1
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects a bridge name with trailing whitespace in the manifest" {
  write_manifest $'vmbr0\n' pool-zfs
  run run_install --manifest "${MANIFEST_FILE}" --dry-run
  assert_failure 1
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects a CLI storage ID with a trailing newline" {
  run run_install --storage $'pool-zfs\n' --dry-run
  assert_failure 2
  assert_line --partial 'storage'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "preflight rejects a manifest storage ID with a trailing newline" {
  write_manifest vmbr0 $'pool-zfs\n'
  run run_install --manifest "${MANIFEST_FILE}" --dry-run
  assert_failure 2
  assert_line --partial 'storage'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "an explicitly empty storage ID is rejected" {
  run run_install --storage "" --dry-run
  assert_failure 2
  assert_line --partial 'storage'
  [[ ! -e "${TEMPLATE_CALLS}" ]]
}

@test "upgrade networking rejects malformed flag CIDR and VLAN before checking root" {
  export _SOC_EUID=1000
  run run_install --dry-run --ip-mode static --ip-range invalid
  assert_failure 2
  assert_output --partial 'invalid ip range'

  run run_install --dry-run --vlan=4095
  assert_failure 2
  assert_output --partial 'invalid vlan tag'

  run run_install --dry-run --vlan=120
  assert_failure 1
  assert_output --partial 'must run as root'
}
