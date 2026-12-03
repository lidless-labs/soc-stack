#!/usr/bin/env bash
# scripts/lib/logging.sh - structured logging for soc-stack
# Reads: SOC_LOG_FILE (path; default /var/log/soc-stack-install.log)
# Writes: log file + stderr

: "${SOC_LOG_FILE:=/var/log/soc-stack-install.log}"

# Create missing directories with a private mode, leaving existing ones alone.
ensure_output_dir() {
  local dir="$1" parent
  [[ -d "${dir}" ]] && return 0
  parent="$(dirname -- "${dir}")" || return 1
  ensure_output_dir "${parent}" || return 1
  mkdir -m 00700 -- "${dir}" 2>/dev/null || [[ -d "${dir}" ]]
}

_soc_append_log() {
  local path="$1" line="$2" dir tmp
  if [[ ! -e "${path}" && ! -L "${path}" ]]; then
    dir="$(dirname -- "${path}")" || return 1
    ensure_output_dir "${dir}" || return 1
    tmp="$(umask 077; mktemp -- "${dir}/.soc-log.XXXXXX")" || return 1
    # Publish the new private log without replacing one created by another writer.
    ln -T -- "${tmp}" "${path}" 2>/dev/null || true
    rm -f -- "${tmp}"
  fi
  [[ ! -L "${path}" && ( -f "${path}" || "${path}" == /dev/null ) ]] || return 1
  (umask 077; printf '%s\n' "${line}" >> "${path}")
}

_soc_log() {
  local level="$1"; shift
  local msg="$*"
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  local line
  printf -v line '[%s] %-5s %s' "${ts}" "${level}" "${msg}"

  _soc_append_log "${SOC_LOG_FILE}" "${line}" 2>/dev/null || true

  case "${level}" in
    ERROR|WARN) printf '%s\n' "${line}" >&2 ;;
    *)          printf '%s\n' "${line}" >&2 ;;
  esac
}

msg_info()  { _soc_log "INFO"  "$*"; }
msg_ok()    { _soc_log "OK"    "$*"; }
msg_warn()  { _soc_log "WARN"  "$*"; }
msg_error() { _soc_log "ERROR" "$*"; }
