#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/var/lib/soc-stack"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  mkdir -p "$(dirname "${SOC_LOG_FILE}")"
  source_lib logging
}

@test "msg_info prints to stderr with INFO marker" {
  run --separate-stderr msg_info "starting up"
  assert_success
  assert [ -z "${output:-}" ]
  # shellcheck disable=SC2154
  [[ "${stderr}" == *"starting up"* ]]
}

@test "msg_info writes to log file with ISO timestamp and INFO level" {
  msg_info "test message"
  grep -E '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}.*\] INFO  test message$' "${SOC_LOG_FILE}"
}

@test "msg_ok writes OK level to log" {
  msg_ok "completed"
  grep "OK    completed" "${SOC_LOG_FILE}"
}

@test "msg_error writes ERROR level to log and stderr" {
  run --separate-stderr msg_error "boom"
  # shellcheck disable=SC2154
  [[ "${stderr}" == *"boom"* ]]
  grep "ERROR boom" "${SOC_LOG_FILE}"
}

@test "msg_warn writes WARN level to log" {
  msg_warn "be careful"
  grep "WARN  be careful" "${SOC_LOG_FILE}"
}

@test "log file is created if directory exists" {
  rm -f "${SOC_LOG_FILE}"
  msg_info "first message"
  [[ -f "${SOC_LOG_FILE}" ]]
}

@test "output permissions: log privately creates a file in a shared parent and appends" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 1775 "${parent}"
  SOC_LOG_FILE="${parent}/install.log"
  umask 0002

  msg_info "first message"
  msg_info "second message"

  [[ "$(stat -c '%a' "${parent}")" == 1775 ]]
  [[ "$(stat -c '%a' "${SOC_LOG_FILE}")" == 600 ]]
  [[ "$(wc -l < "${SOC_LOG_FILE}")" -eq 2 ]]
}

@test "strict output paths: logger rejects symlinked ancestors and reports the error" {
  local target="${BATS_TEST_TMPDIR}/target"
  mkdir "${target}"
  ln -s "${target}" "${BATS_TEST_TMPDIR}/link"
  SOC_LOG_FILE="${BATS_TEST_TMPDIR}/link/missing/installer.log"

  run msg_info "still visible"

  assert_failure
  assert_output --partial 'symlink'
  assert_output --partial 'still visible'
  [[ ! -e "${target}/missing" ]]
}

@test "strict output paths: logger refuses a destination symlink with a nonzero status" {
  local target="${BATS_TEST_TMPDIR}/destination"
  printf '%s\n' 'original contents' > "${target}"
  ln -s "${target}" "${SOC_LOG_FILE}"

  run msg_info "still visible"

  assert_failure
  assert_output --partial 'symlink'
  assert_output --partial 'still visible'
  [[ "$(cat "${target}")" == 'original contents' ]]
}
