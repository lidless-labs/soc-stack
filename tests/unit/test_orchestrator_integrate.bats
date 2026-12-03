#!/usr/bin/env bats
# Exit-code contract + integration phase state tracking

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/var/lib/soc-stack"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  export SOC_SECRETS_DIR="${SOC_STATE_DIR}/secrets"
  mkdir -p "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"

  # Point the orchestrator at a fake components dir we control
  COMPONENTS_DIR="${BATS_TEST_TMPDIR}/components"
  mkdir -p "${COMPONENTS_DIR}"

  parse_args --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"
  source_libs
  lxc_has_tag() { [[ "$1" == 7000 && "$2" == soc-stack-fixture ]]; }
}

# make_component <name> <integrate-exit-code> [deployed]
make_component() {
  local name="$1"
  local rc="$2"
  local deployed="${3:-yes}"
  mkdir -p "${COMPONENTS_DIR}/${name}"
  printf '#!/usr/bin/env bash\nexit %s\n' "${rc}" > "${COMPONENTS_DIR}/${name}/integrate.sh"
  chmod +x "${COMPONENTS_DIR}/${name}/integrate.sh"
  if [[ "${deployed}" == "yes" ]]; then
    state_set "${name}" status "deployed"
    state_set "${name}" lxc.vmid 7000
    state_set "${name}" lxc.owner_tag soc-stack-fixture
  fi
}

@test "deploy_exit_status: all succeeded -> 0" {
  run deploy_exit_status 0 3
  assert_success
  assert_output "0"
}

@test "deploy_exit_status: all failed -> 3" {
  run deploy_exit_status 2 0
  assert_success
  assert_output "3"
}

@test "deploy_exit_status: mixed -> 5" {
  run deploy_exit_status 1 2
  assert_success
  assert_output "5"
}

@test "integrate_all returns 0 when every integrate.sh succeeds" {
  make_component alpha 0
  make_component beta 0
  run integrate_all
  assert_success
}

@test "integrate_all returns non-zero when an integrate.sh fails" {
  make_component alpha 0
  make_component beta 1
  run integrate_all
  assert_failure
}

@test "integrate_all marks integration.status=integrated on success" {
  make_component alpha 0
  integrate_all
  [[ "$(state_get alpha "integration.status")" == "integrated" ]]
}

@test "integrate_all marks integration.status=failed on failure" {
  make_component alpha 1
  integrate_all || true
  [[ "$(state_get alpha "integration.status")" == "failed" ]]
}

@test "integrate_all records a warning for a failed integrate.sh" {
  make_component alpha 1
  integrate_all || true
  [[ ${#SOC_WARNINGS[@]} -gt 0 ]]
  [[ "${SOC_WARNINGS[0]}" == *"alpha"* ]]
}

@test "integrate_all skips components that are not deployed" {
  make_component alpha 1 no
  run integrate_all
  assert_success
  [[ -z "$(state_get alpha "integration.status")" ]]
}

@test "integrate_all is a no-op under --no-integrate" {
  make_component alpha 1
  OPT_NO_INTEGRATE=1
  run integrate_all
  assert_success
}

# Exercise main and the real integration entrypoints with isolated state and
# external commands replaced before anything can reach a host or network.
run_install() {
  source_libs() { :; }
  check_root() { :; }
  check_proxmox_version() { :; }
  bootstrap_deps() { :; }
  check_deps() { :; }
  check_bridge() { :; }
  check_storage() { :; }
  check_static_address_conflicts() { :; }
  deploy_one() { [[ "$1" != "${FAIL_DEPLOY:-}" ]]; }

  run main --non-interactive --components "$1" --storage local     --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"     --json-out "${BATS_TEST_TMPDIR}/result.json"     --mcp-config-out "${BATS_TEST_TMPDIR}/mcp.json"     --navigator-out "${BATS_TEST_TMPDIR}/navigator.json"
}

use_real_integration() {
  local component="$1"
  make_component "${component}" 0
  printf '#!/usr/bin/env bash\nexec %q\n'     "${REPO_ROOT}/scripts/components/${component}/integrate.sh"     > "${COMPONENTS_DIR}/${component}/integrate.sh"
}

mock_thehive() {
  use_real_integration thehive-cortex
  state_set thehive-cortex thehive.url https://192.0.2.1
  state_set thehive-cortex thehive.api_key fixture
  state_set thehive-cortex cortex.url https://192.0.2.2
  state_set thehive-cortex cortex.api_key fixture
  curl() {
    if [[ " $* " == *" -X PUT "* ]]; then
      [[ "${PUT_OK:-0}" == 1 ]]
    else
      printf '%s\n' '{"servers":[]}'
    fi
  }
  export -f curl
}

@test "failed Cortex configuration degrades integration and exits 4" {
  mock_thehive

  run_install thehive-cortex
  assert_failure 4
  jq -e '
    .integrations == [{component:"thehive-cortex",name:"thehive-to-cortex",status:"degraded",
                       reason:"TheHive rejected or could not complete Cortex configuration"}] and
    .errors == [{component:"thehive-cortex",name:"thehive-to-cortex",phase:"integration",status:"degraded",
                 reason:"TheHive rejected or could not complete Cortex configuration"}] and
    .components[0].credentials == null and
    .components[0].thehive.api_key == "REDACTED"
  ' "${BATS_TEST_TMPDIR}/result.json"
}

@test "missing Zeek log transport degrades integration and preserves mixed exit 5" {
  use_real_integration dashboards
  make_component zeek-suricata 0
  state_set zeek-suricata lxc.vmid 999999999
  lxc_has_tag() { [[ "$2" == soc-stack-fixture ]]; }
  pct() { [[ "$1" == config ]] && printf '%s\n' 'hostname: fixture'; }
  export -f pct

  run_install dashboards,zeek-suricata
  assert_failure 4
  jq -e '.integrations[] | select(.component == "dashboards") |
    .status == "degraded" and .reason == "Zeek log source is unavailable on the host"'     "${BATS_TEST_TMPDIR}/result.json"

  FAIL_DEPLOY=misp run_install dashboards,zeek-suricata,misp
  assert_failure 5
  jq -e '.errors | map([.component,.phase,.status,.reason]) == [
    ["misp","deployment","failed","Component deployment failed"],
    ["dashboards","integration","degraded","Zeek log source is unavailable on the host"]
  ]' "${BATS_TEST_TMPDIR}/result.json"
}

@test "dashboards without deployed Zeek skips by design and exits 0" {
  use_real_integration dashboards
  pct() { return 99; }
  export -f pct

  run_install dashboards
  assert_success
  jq -e '.errors == [] and .integrations == [
    {component:"dashboards",name:"zeek-logs-to-dashboards",status:"skipped",reason:"Zeek is not deployed"}
  ]' "${BATS_TEST_TMPDIR}/result.json"
}

@test "healthy Cortex rerun replaces an earlier degraded outcome and exits 0" {
  mock_thehive
  state_set thehive-cortex integration.status degraded
  state_set thehive-cortex integration.reason "Previous fixture reason"

  export PUT_OK=1
  run_install thehive-cortex
  assert_success
  jq -e '.errors == [] and .integrations == [
    {component:"thehive-cortex",name:"thehive-to-cortex",status:"integrated",
     reason:"TheHive Cortex connection configured"}
  ]' "${BATS_TEST_TMPDIR}/result.json"
}

@test "hard integration failure and recorded deployment failure reach the JSON" {
  make_component alpha 1
  state_set misp status failed
  state_set misp error "Database readiness timed out"

  run integrate_all
  assert_failure
  emit_final_json "${BATS_TEST_TMPDIR}/result.json"
  jq -e '
    .integrations == [{component:"alpha",name:"alpha",status:"failed",reason:"Integration script failed"}] and
    .errors == [
      {component:"misp",phase:"deployment",status:"failed",reason:"Database readiness timed out"},
      {component:"alpha",name:"alpha",phase:"integration",status:"failed",reason:"Integration script failed"}
    ]
  ' "${BATS_TEST_TMPDIR}/result.json"
}

@test "health probe carries degraded integration status through a passing service check" {
  COMPONENTS_DIR="${REPO_ROOT}/scripts/components"
  state_set wazuh status deployed
  state_set wazuh lxc.vmid 201
  state_set wazuh integration.status degraded
  export MOCK_PCT_STATUS=running MOCK_PCT_VERIFY_EXIT=0

  run health_probe_component wazuh
  assert_success
  jq -e '.verify.status == "pass" and .observed_status == "degraded"' <<< "${output}"
}
