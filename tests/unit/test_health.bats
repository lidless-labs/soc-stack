#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/var/lib/soc-stack"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  export SOC_SECRETS_DIR="${SOC_STATE_DIR}/secrets"
  export COMPONENTS_DIR="${REPO_ROOT}/scripts/components"
  export MOCK_PCT_CALLS_LOG="${BATS_TEST_TMPDIR}/pct-calls.log"
  mkdir -p "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"
  : > "${MOCK_PCT_CALLS_LOG}"

  source_lib logging
  source "${REPO_ROOT}/scripts/lib/json-out.sh"
  source_lib idempotency
  source_lib lxc
  source_lib health
}

@test "health_check_artifact reports missing required artifact" {
  run health_check_artifact result_json "${BATS_TEST_TMPDIR}/missing.json" 1
  assert_success
  jq -e '.status == "missing" and .exists == false and .required == true' <<< "${output}"
}

@test "health_check_artifact reports malformed JSON" {
  local path="${BATS_TEST_TMPDIR}/bad.json"
  printf 'not-json\n' > "${path}"
  run health_check_artifact result_json "${path}" 1
  assert_success
  jq -e '.status == "malformed" and .exists == true and .valid_json == false' <<< "${output}"
}

@test "health_check_artifact reports ok for valid JSON" {
  local path="${BATS_TEST_TMPDIR}/ok.json"
  printf '{"version":"1.0"}\n' > "${path}"
  run health_check_artifact result_json "${path}" 1
  assert_success
  jq -e '.status == "ok" and .valid_json == true' <<< "${output}"
}

@test "health_probe_component: running LXC with failed verify is unhealthy" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201
  state_set wazuh "lxc.hostname" "s3-wazuh"
  state_set wazuh "integration.status" "integrated"

  export MOCK_PCT_STATUS=running
  export MOCK_PCT_EXIT=0
  export MOCK_PCT_VERIFY_EXIT=1

  run health_probe_component wazuh
  assert_success
  jq -e '
    .lxc.running == true
    and .verify.status == "fail"
    and .observed_status == "unhealthy"
  ' <<< "${output}"
}

@test "health_probe_component: running LXC with passing verify is healthy" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201
  state_set wazuh "integration.status" "integrated"

  export MOCK_PCT_STATUS=running
  export MOCK_PCT_EXIT=0
  export MOCK_PCT_VERIFY_EXIT=0

  run health_probe_component wazuh
  assert_success
  jq -e '
    .lxc.running == true
    and .verify.status == "pass"
    and .observed_status == "healthy"
  ' <<< "${output}"
}

@test "health_probe_component: stopped LXC is unhealthy without claiming verify pass" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201

  export MOCK_PCT_STATUS=stopped
  export MOCK_PCT_EXIT=0

  run health_probe_component wazuh
  assert_success
  jq -e '
    .lxc.running == false
    and .verify.status == "skipped"
    and .observed_status == "unhealthy"
  ' <<< "${output}"
}

@test "emit_health_report: missing result artifact prevents overall healthy" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201
  state_set wazuh "integration.status" "integrated"

  export MOCK_PCT_STATUS=running
  export MOCK_PCT_VERIFY_EXIT=0

  local out="${BATS_TEST_TMPDIR}/health.json"
  local missing_result="${BATS_TEST_TMPDIR}/no-result.json"
  run emit_health_report "${out}" "wazuh" "${missing_result}" "${BATS_TEST_TMPDIR}/no-mcp.json"
  [[ "$status" -eq 1 ]]
  jq -e '
    .overall_status == "unhealthy"
    and (.artifacts[] | select(.name == "result_json") | .status == "missing")
    and (.components[] | select(.name == "wazuh") | .observed_status == "healthy")
  ' "${out}"
}

@test "emit_health_report: malformed result artifact prevents overall healthy" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201
  state_set wazuh "integration.status" "integrated"

  export MOCK_PCT_STATUS=running
  export MOCK_PCT_VERIFY_EXIT=0

  local out="${BATS_TEST_TMPDIR}/health.json"
  local bad_result="${BATS_TEST_TMPDIR}/bad-result.json"
  printf '{{{' > "${bad_result}"

  run emit_health_report "${out}" "wazuh" "${bad_result}" "${BATS_TEST_TMPDIR}/no-mcp.json"
  [[ "$status" -eq 1 ]]
  jq -e '
    .overall_status == "unhealthy"
    and (.artifacts[] | select(.name == "result_json") | .status == "malformed")
  ' "${out}"
}

@test "emit_health_report: healthy stack with valid artifacts exits 0" {
  state_set wazuh status "deployed"
  state_set wazuh "lxc.vmid" 201
  state_set wazuh "integration.status" "integrated"

  export MOCK_PCT_STATUS=running
  export MOCK_PCT_VERIFY_EXIT=0

  local out="${BATS_TEST_TMPDIR}/health.json"
  local result="${BATS_TEST_TMPDIR}/result.json"
  printf '{"version":"1.0","components":[]}\n' > "${result}"

  run emit_health_report "${out}" "wazuh" "${result}" "${BATS_TEST_TMPDIR}/no-mcp.json"
  assert_success
  jq -e '
    .kind == "health_report"
    and .overall_status == "healthy"
    and (.components | length == 1)
  ' "${out}"
}

@test "installer health report probes MCP only when explicitly selected" {
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
  source_libs() { :; }
  check_root() { :; }

  local component
  for component in "${COMPONENTS_KNOWN[@]}"; do
    state_set "${component}" status deployed
    state_set "${component}" lxc.vmid 201
  done
  export MOCK_PCT_STATUS=running
  export MOCK_PCT_VERIFY_EXIT=0

  local out="${BATS_TEST_TMPDIR}/health.json"
  local result="${BATS_TEST_TMPDIR}/result.json"
  printf '{}\n' > "${result}"
  local args=(--health-report --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"
    --json-out "${result}" --health-report-out "${out}"
    --mcp-config-out "${BATS_TEST_TMPDIR}/mcp-clients.json")

  run main "${args[@]}" --components all
  assert_success
  jq -e '
    .overall_status == "healthy"
    and (.components | map(.name)) == ["wazuh","thehive-cortex","misp","zeek-suricata","dashboards"]
    and (.artifacts[] | select(.name == "mcp_config") | .required == false and .exists == false)
  ' "${out}"

  run main "${args[@]}" --components wazuh,mcp
  assert_failure 1
  jq -e '
    (.components | map(.name)) == ["wazuh","mcp"]
    and (.artifacts[] | select(.name == "mcp_config") | .required == true and .status == "missing")
  ' "${out}"
}

@test "installer health report follows a manifest component selection" {
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
  source_libs() { :; }
  check_root() { :; }

  state_set wazuh status deployed
  state_set wazuh lxc.vmid 201
  state_set mcp status failed
  export MOCK_PCT_STATUS=running
  export MOCK_PCT_VERIFY_EXIT=0

  local out="${BATS_TEST_TMPDIR}/health.json"
  local result="${BATS_TEST_TMPDIR}/result.json"
  local manifest="${BATS_TEST_TMPDIR}/stack.json"
  printf '{}\n' > "${result}"
  printf '%s\n' '{"components":["wazuh","mcp"]}' > "${manifest}"

  run main --health-report --manifest "${manifest}" --state-dir "${SOC_STATE_DIR}" \
    --log-file "${SOC_LOG_FILE}" --json-out "${result}" --health-report-out "${out}" \
    --mcp-config-out "${BATS_TEST_TMPDIR}/mcp-clients.json"
  assert_failure 1
  jq -e '(.components | map(.name)) == ["wazuh","mcp"] and .overall_status != "healthy"' "${out}"
}

@test "health_overall_status: running verify-fail component is unhealthy" {
  local comps arts
  comps='[{"observed_status":"unhealthy"}]'
  arts='[{"required":true,"status":"ok"}]'
  run health_overall_status "${comps}" "${arts}"
  assert_success
  assert_output "unhealthy"
}

@test "health passes custom state directory as one argument and verifies all deployed MCP units" {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/custom state"
  mkdir -p "${SOC_STATE_DIR}/state"
  local count
  # Execute the real verifier behind a harmless pct adapter, retaining argv boundaries.
  lxc_exists() { return 0; }
  lxc_running() { return 0; }
  lxc_push_script() { return 0; }
  pct() {
    [[ "$#" == 6 && "$1" == exec && "$2" == 9999 && "$3" == -- && "$4" == bash ]]
    [[ "$6" == "${SOC_STATE_DIR}" ]] || return 99
    bash "${REPO_ROOT}/scripts/components/mcp/verify.sh" "$6"
  }
  systemctl() {
    printf '%s\n' "$*" >> "${MOCK_PCT_CALLS_LOG}"
    [[ "$*" != *soc-mcp-sophos.service* ]]
  }
  export -f systemctl
  for count in 7 9; do
    jq -n --argjson count "${count}" '{status:"deployed",lxc:{vmid:9999},
      mcp_endpoints:(["wazuh","thehive","cortex","misp","zeek","suricata","mitre","rapid7","sophos"][:$count] | map({name:.}))}' > "${SOC_STATE_DIR}/state/mcp.json"
    : > "${MOCK_PCT_CALLS_LOG}"
    run --separate-stderr health_probe_component mcp
    assert_success
    if [[ "${count}" == 7 ]]; then
      jq -e '.verify.status == "pass" and .observed_status == "healthy"' <<< "${output}"
    else
      # The optional disabled unit must make health unhealthy, even without opt-in env.
      jq -e '.verify.status == "fail" and .observed_status == "unhealthy"' <<< "${output}"
    fi
    [[ "$(wc -l < "${MOCK_PCT_CALLS_LOG}")" -eq "${count}" ]]
  done
}

@test "output permissions: degraded health report preserves shared parent and matches stdout" {
  local parent="${BATS_TEST_TMPDIR}/shared"
  mkdir -m 1775 "${parent}"

  run emit_health_report "${parent}/health.json" wazuh "${parent}/missing-result.json"

  assert_failure 1
  [[ "$(stat -c '%a' "${parent}")" == 1775 ]]
  [[ "$(stat -c '%a' "${parent}/health.json")" == 600 ]]
  [[ "${output}" == "$(cat "${parent}/health.json")" ]]
}

@test "strict output paths: failed health serialization preserves the prior report" {
  export OPT_HEALTH_REPORT_OUT="${BATS_TEST_TMPDIR}/health.json"
  export OPT_JSON_OUT="${BATS_TEST_TMPDIR}/missing-result.json"
  export OPT_COMPONENTS=wazuh
  printf '%s\n' 'previous report' > "${OPT_HEALTH_REPORT_OUT}"
  jq() {
    if [[ "${*: -1}" == *'kind: "health_report"'* ]]; then
      printf '%s\n' 'partial report'
      return 5
    fi
    command jq "$@"
  }

  run run_health_report

  assert_failure
  refute_output --partial 'partial report'
  [[ "$(cat "${OPT_HEALTH_REPORT_OUT}")" == 'previous report' ]]
}
