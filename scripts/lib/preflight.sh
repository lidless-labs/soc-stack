#!/usr/bin/env bash
# scripts/lib/preflight.sh - environment readiness checks
# Requires: lib/logging.sh, lib/network.sh sourced first

check_root() {
  local effective_uid="${_SOC_EUID:-${EUID}}"
  if [[ ${effective_uid} -ne 0 ]]; then
    msg_error "must run as root (got EUID=${effective_uid})"
    return 1
  fi
}

check_proxmox_version() {
  if ! command -v pveversion >/dev/null 2>&1; then
    msg_error "pveversion not found - this script must run on a Proxmox VE host"
    return 1
  fi
  local ver major
  ver="$(pveversion 2>/dev/null | head -1 | grep -oE '/[0-9]+\.[0-9]+' | head -1 | tr -d /)"
  major="${ver%%.*}"
  if [[ -z "${major}" ]] || (( major < 7 )); then
    msg_error "Proxmox VE ${ver:-unknown} not supported (requires Proxmox VE 7 or later)"
    return 1
  fi
  msg_ok "Proxmox VE ${ver} detected"
}

check_deps() {
  local missing=()
  local dep
  for dep in jq curl wget openssl; do
    command -v "${dep}" >/dev/null 2>&1 || missing+=("${dep}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    msg_error "missing dependencies: ${missing[*]} (install with: apt-get install -y ${missing[*]})"
    return 1
  fi
}

check_bridge() {
  local bridge="$1"
  if ! validate_bridge "${bridge}" 2>/dev/null; then
    msg_error "bridge ${bridge} not found on host"
    return 1
  fi
}

# List active container storage in the order reported by Proxmox.
list_active_rootdir_storage() {
  local status
  if ! status="$(LC_ALL=C pvesm status --content rootdir)"; then
    msg_error "could not query Proxmox storage for rootdir support"
    return 1
  fi
  awk 'NF >= 7 && $3 == "active" {print $1}' <<< "${status}"
}

detect_storage() {
  local pools
  pools="$(list_active_rootdir_storage)" || return 1
  if [[ -z "${pools}" ]]; then
    msg_error "no active storage supporting rootdir on host"
    return 1
  fi
  printf '%s\n' "${pools%%$'\n'*}"
}

check_storage() {
  local storage="$1" pools
  pools="$(list_active_rootdir_storage)" || return 1
  if [[ -z "${storage}" || "${storage}" == *$'\n'* ]] ||
     ! grep -Fxq -- "${storage}" <<< "${pools}"; then
    msg_error "storage ${storage} is not an active pool supporting rootdir on host"
    return 1
  fi
}

# bootstrap_deps
# Installs missing required deps (jq curl wget openssl) via apt-get.
# Idempotent: no-op if all are present.
# Returns 0 on success, non-zero if any install fails.
bootstrap_deps() {
  local deps=(jq curl wget openssl)
  local missing=()
  local dep
  for dep in "${deps[@]}"; do
    command -v "${dep}" >/dev/null 2>&1 || missing+=("${dep}")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi

  msg_info "installing missing deps: ${missing[*]}"
  if ! apt-get update -qq >/dev/null 2>&1; then
    msg_error "apt-get update failed"
    return 1
  fi
  if ! apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1; then
    msg_error "apt-get install failed for: ${missing[*]}"
    return 1
  fi
  msg_ok "installed: ${missing[*]}"
}
