#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/var/lib/soc-stack"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  mkdir -p "${SOC_STATE_DIR}/state"
  source_lib logging
  source_lib json_out 2>/dev/null || source "${REPO_ROOT}/scripts/lib/json-out.sh"
}

@test "state_set creates state file if missing" {
  state_set wazuh status "deployed"
  [[ -f "${SOC_STATE_DIR}/state/wazuh.json" ]]
  jq -e '.status == "deployed"' "${SOC_STATE_DIR}/state/wazuh.json"
}

@test "state_set updates existing field without losing others" {
  state_set wazuh status "deployed"
  state_set wazuh url "https://198.51.100.10"
  jq -e '.status == "deployed" and .url == "https://198.51.100.10"' "${SOC_STATE_DIR}/state/wazuh.json"
}

@test "state_set handles nested keys via dot notation" {
  state_set wazuh "lxc.vmid" 201
  jq -e '.lxc.vmid == 201' "${SOC_STATE_DIR}/state/wazuh.json"
}

@test "state_set keeps existing state when jq fails after writing output" {
  local state_file="${SOC_STATE_DIR}/state/wazuh.json"
  local previous='{"status":"deployed","lxc":{"vmid":201}}'
  printf '%s\n' "${previous}" > "${state_file}"
  jq() {
    if [[ "$1" == "--argjson" || "$1" == "-e" && "$2" == "--argjson" ]]; then
      printf '{"status":'
      return 5
    fi
    command jq "$@"
  }

  run state_set wazuh status failed
  assert_failure
  [[ "$(cat "${state_file}")" == "${previous}" ]]
  [[ "$(find "${SOC_STATE_DIR}/state" -maxdepth 1 -type f | wc -l)" -eq 1 ]]
}

@test "state_set leaves no state file on a failed first update" {
  jq() {
    if [[ "$1" == "--argjson" || "$1" == "-e" && "$2" == "--argjson" ]]; then
      return 5
    fi
    command jq "$@"
  }

  run state_set wazuh status failed
  assert_failure
  [[ -z "$(find "${SOC_STATE_DIR}/state" -mindepth 1 -maxdepth 1 -type f)" ]]
}

@test "state_get reads a field" {
  state_set wazuh status "deployed"
  run state_get wazuh status
  assert_success
  assert_output "deployed"
}

@test "state_get on missing field returns empty" {
  state_set wazuh status "deployed"
  run state_get wazuh "missing"
  assert_success
  assert_output ""
}

@test "state_get on missing component returns empty" {
  run state_get "does-not-exist" status
  assert_success
  assert_output ""
}

@test "emit_final_json writes valid JSON with all component states" {
  state_set wazuh status "deployed"
  state_set wazuh url "https://198.51.100.10"
  state_set wazuh "credentials.password" "secret-password"
  state_set misp  status "failed"
  state_set misp  error "compose pull timeout"

  local out="${BATS_TEST_TMPDIR}/result.json"
  emit_final_json "${out}"

  jq -e '.version == "1.0"' "${out}"
  jq -e '.components | length == 2' "${out}"
  jq -e '.components[] | select(.name == "wazuh") | .status == "deployed"' "${out}"
  jq -e '.components[] | select(.name == "wazuh") | .credentials.password == "REDACTED"' "${out}"
  jq -e '.components[] | select(.name == "misp")  | .status == "failed"' "${out}"
}

@test "emit_final_json includes installed_at ISO timestamp" {
  state_set wazuh status "deployed"
  local out="${BATS_TEST_TMPDIR}/result.json"
  emit_final_json "${out}"
  jq -e '.installed_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' "${out}"
}

@test "emit_final_json includes raw secrets only when explicitly requested" {
  state_set wazuh status "deployed"
  state_set wazuh "credentials.password" "secret-password"
  local out="${BATS_TEST_TMPDIR}/result.json"

  emit_final_json "${out}" 1

  jq -e '.components[] | select(.name == "wazuh") | .credentials.password == "secret-password"' "${out}"
}

@test "emit_final_json redacts alternate secret names and URL passwords" {
  local out="${BATS_TEST_TMPDIR}/result.json"
  printf '%s\n' '{
    "status":"deployed",
    "credentials":{"user":"demo","pw":"fixture","adminPass":"fixture","passwd":"fixture","PWD":"fixture"},
    "endpoints":[{"bearer":"fixture","credential":"fixture","private_key":"fixture",
                  "tokens":["fixture"],"url":"https://demo:fixture@192.0.2.1/path"}],
    "bypass":false
  }' > "${SOC_STATE_DIR}/state/wazuh.json"

  emit_final_json "${out}"
  jq -e '.components[0] |
    .status == "deployed" and .bypass == false and
    .credentials == {user:"demo",pw:"REDACTED",adminPass:"REDACTED",passwd:"REDACTED",PWD:"REDACTED"} and
    .endpoints[0] == {bearer:"REDACTED",credential:"REDACTED",private_key:"REDACTED",
                      tokens:"REDACTED",url:"https://demo:REDACTED@192.0.2.1/path"}' "${out}"
}

@test "emit_final_json records warning array from environment" {
  state_set mcp status "deployed"
  local out="${BATS_TEST_TMPDIR}/result.json"

  SOC_WARNINGS_JSON='["mcp selected without wazuh"]' emit_final_json "${out}"

  jq -e '.warnings[0] == "mcp selected without wazuh"' "${out}"
}

@test "emit_final_json writes mode 0600 output" {
  state_set wazuh status "deployed"
  local out="${BATS_TEST_TMPDIR}/result.json"
  emit_final_json "${out}"

  local mode
  mode="$(stat -c "%a" "${out}")"
  [[ "${mode}" == "600" ]]
}

@test "output permissions: result keeps shared parent and secures state and secrets" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 1775 "${parent}"
  mkdir -p "${SOC_SECRETS_DIR}"
  chmod 0775 "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"

  emit_final_json "${parent}/result.json"

  [[ "$(stat -c '%a' "${parent}")" == 1775 ]]
  [[ "$(stat -c '%a' "${SOC_STATE_DIR}/state")" == 700 ]]
  [[ "$(stat -c '%a' "${SOC_SECRETS_DIR}")" == 700 ]]
}

@test "output permissions: result is absent until serialization completes" {
  local out="${BATS_TEST_TMPDIR}/result.json"
  umask 0002
  jq() {
    if [[ " $* " == *" --arg installed_at "* ]]; then
      [[ ! -e "${out}" ]] || return 1
    fi
    command jq "$@"
  }

  emit_final_json "${out}"

  [[ "$(stat -c '%a' "${out}")" == 600 ]]
  jq -e '.version == "1.0"' "${out}"
}

@test "output permissions: failed result serialization preserves the prior report" {
  local out="${BATS_TEST_TMPDIR}/shared/result.json"
  mkdir -m 1775 "${out%/*}"
  printf '%s\n' 'previous report' > "${out}"
  jq() {
    if [[ " $* " == *" --arg installed_at "* ]]; then
      printf '%s\n' 'partial report'
      return 5
    fi
    command jq "$@"
  }

  run emit_final_json "${out}"
  assert_failure
  [[ "$(cat "${out}")" == 'previous report' ]]
  [[ "$(find "${out%/*}" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]]
}

@test "strict output paths: report refuses a symlink before creating missing parents" {
  local target="${BATS_TEST_TMPDIR}/target"
  mkdir "${target}"
  ln -s "${target}" "${BATS_TEST_TMPDIR}/link"

  run emit_final_json "${BATS_TEST_TMPDIR}/link/missing/result.json"

  assert_failure
  assert_output --partial 'symlink'
  [[ ! -e "${target}/missing" ]]
}

@test "strict output paths: report refuses a writable parent without sticky bit" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 0775 "${parent}"

  run emit_final_json "${parent}/result.json"

  assert_failure
  assert_output --partial 'sticky bit'
  [[ ! -e "${parent}/result.json" ]]
  [[ "$(stat -c '%a' "${parent}")" == 775 ]]
}

@test "strict output paths: report creates private parents inside a sticky directory" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 1777 "${parent}"
  umask 0002

  run emit_final_json "${parent}/one/two/result.json"

  assert_success
  [[ "$(stat -c '%a' "${parent}")" == 1777 ]]
  [[ "$(stat -c '%a' "${parent}/one")" == 700 ]]
  [[ "$(stat -c '%a' "${parent}/one/two")" == 700 ]]
  [[ "$(stat -c '%a' "${parent}/one/two/result.json")" == 600 ]]
}

@test "strict output paths: report refuses a foreign-owned sticky parent" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 1777 "${parent}"

  python3 - "${REPO_ROOT}/scripts/lib/output_path.py" "${parent}" <<'PY'
import os
import runpy
import sys
from types import SimpleNamespace
from unittest.mock import patch

helper_path, parent = sys.argv[1:]
helper = runpy.run_path(helper_path)
wanted = os.stat(parent)
real_fstat = os.fstat

def foreign_parent(fd):
    info = real_fstat(fd)
    if (info.st_dev, info.st_ino) == (wanted.st_dev, wanted.st_ino):
        return SimpleNamespace(st_uid=os.geteuid() + 1, st_mode=info.st_mode)
    return info

with patch.object(os, "fstat", side_effect=foreign_parent):
    try:
        with helper["output_parent"](os.path.join(parent, "result.json")):
            raise AssertionError("foreign-owned output parent was accepted")
    except PermissionError as error:
        assert "owned by root or the installer user" in str(error), error
PY
}

@test "strict output paths: report writes through the private creation descriptor" {
  local out="${BATS_TEST_TMPDIR}/result.json"

  python3 - "${REPO_ROOT}/scripts/lib/output_path.py" "${out}" <<'PY'
import io
import os
import runpy
import shutil
import stat
import sys
from unittest.mock import patch

helper_path, destination = sys.argv[1:]
helper = runpy.run_path(helper_path)
real_open = os.open
created = []
payload = b'{"ok":true}\n'
parent_dir = os.path.dirname(destination)
previous_entries = set(os.listdir(parent_dir))

def remember_creation(path, flags, *args, **kwargs):
    fd = real_open(path, flags, *args, **kwargs)
    assert flags & os.O_EXCL and flags & os.O_NOFOLLOW
    assert stat.S_IMODE(os.fstat(fd).st_mode) == 0o600
    created.append(fd)
    return fd

def check_write(source, output):
    assert created == [output.fileno()]
    assert not os.path.lexists(destination)
    output.write(source.read())

with helper["output_parent"](destination) as (parent, name):
    with patch.object(os, "open", side_effect=remember_creation):
        with patch.object(shutil, "copyfileobj", side_effect=check_write):
            helper["write_report"](parent, name, io.BytesIO(payload))
with open(destination, "rb") as report:
    assert report.read() == payload
assert set(os.listdir(parent_dir)) == previous_entries | {name}
PY
}
