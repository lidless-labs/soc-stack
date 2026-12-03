#!/usr/bin/env bash
# scripts/lib/secrets.sh - password generation + secret persistence
# Requires: lib/logging.sh sourced first
# Reads: SOC_SECRETS_DIR (default /var/lib/soc-stack/secrets)

: "${SOC_SECRETS_DIR:=/var/lib/soc-stack/secrets}"

# gen_password [length]
# Emits an alnum + safe-special password of given length (default 24).
# Safe chars only - no shell metacharacters that would need quoting.
#
gen_password() {
  local len="${1:-24}"
  local charset='A-Za-z0-9_+=.-'
  local length read_bytes password
  [[ "${len}" =~ ^[0-9]+$ ]] && [ "${len}" -ge 0 ] || return 1
  length=$((10#${len}))
  [ "${length}" -gt 0 ] || return 0
  # Read a finite sample with room for rejected characters, then let tr drain it.
  read_bytes=$((length * 8 + 256))
  ((read_bytes >= 256 && (read_bytes - 256) / 8 == length)) || return 1
  password="$(
    set -o pipefail
    head -c "${read_bytes}" /dev/urandom | LC_ALL=C tr -dc "${charset}"
  )" || return 1
  [ "${#password}" -ge "${length}" ] || return 1
  printf '%s' "${password:0:length}"
}

# store_secret <name> <value>
# Writes value to ${SOC_SECRETS_DIR}/<name>.txt with mode 0600.
store_secret() {
  local name="$1"
  local value="$2"
  local f="${SOC_SECRETS_DIR}/${name}.txt"

  # Subshell umask: dir and file are born private, no permissive window
  # between create and chmod even with a loose inherited umask.
  (
    umask 0077
    mkdir -p "${SOC_SECRETS_DIR}" || exit 1
    chmod 700 "${SOC_SECRETS_DIR}" 2>/dev/null || true
    printf '%s' "${value}" > "${f}" || exit 1
    chmod 600 "${f}"
  )
}

# get_secret <name>
# Prints stored value to stdout, or empty string if missing.
get_secret() {
  local name="$1"
  local f="${SOC_SECRETS_DIR}/${name}.txt"
  if [[ -f "${f}" ]]; then
    cat "${f}"
  fi
}
