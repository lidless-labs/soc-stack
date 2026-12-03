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
