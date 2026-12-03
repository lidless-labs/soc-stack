#!/usr/bin/env bash
# scripts/lib/logging.sh - structured logging for soc-stack
# Reads: SOC_LOG_FILE (path; default /var/log/soc-stack-install.log)
# Writes: log file + stderr

: "${SOC_LOG_FILE:=/var/log/soc-stack-install.log}"

_SOC_OUTPUT_HELPER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/output_path.py"

_soc_write_output() {
  python3 -I "${_SOC_OUTPUT_HELPER}" "$@"
}

_soc_log() {
  local level="$1"; shift
  local msg="$*"
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  local line
  printf -v line '[%s] %-5s %s' "${ts}" "${level}" "${msg}"

  printf '%s\n' "${line}" >&2
  if [[ "${SOC_LOG_FILE}" != /dev/null ]]; then
    _soc_write_output log "${SOC_LOG_FILE}" <<< "${line}"
  fi
}

msg_info()  { _soc_log "INFO"  "$*"; }
msg_ok()    { _soc_log "OK"    "$*"; }
msg_warn()  { _soc_log "WARN"  "$*"; }
msg_error() { _soc_log "ERROR" "$*"; }
