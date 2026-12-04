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
  run integrate_all alpha beta
  assert_success
}

@test "integrate_all returns non-zero when an integrate.sh fails" {
  make_component alpha 0
  make_component beta 1
  run integrate_all alpha beta
  assert_failure
}

@test "integrate_all records a skip when a successful script records no outcomes" {
  make_component alpha 0
  integrate_all alpha
  [[ "$(state_get alpha "integration.status")" == "skipped" ]]
}

@test "integrate_all marks integration.status=failed on failure" {
  make_component alpha 1
  integrate_all alpha || true
  [[ "$(state_get alpha "integration.status")" == "failed" ]]
}

@test "integrate_all records a warning for a failed integrate.sh" {
  make_component alpha 1
  integrate_all alpha || true
  [[ ${#SOC_WARNINGS[@]} -gt 0 ]]
  [[ "${SOC_WARNINGS[0]}" == *"alpha"* ]]
}

@test "integrate_all skips components that are not deployed" {
  make_component alpha 1 no
  run integrate_all alpha beta
  assert_success
  [[ -z "$(state_get alpha "integration.status")" ]]
}

@test "integrate_all is a no-op under --no-integrate" {
  make_component alpha 1
  OPT_NO_INTEGRATE=1
  run integrate_all alpha beta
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

  run main --non-interactive --components "$1" --storage local \
    --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}" \
    --json-out "${BATS_TEST_TMPDIR}/result.json" \
    --mcp-config-out "${BATS_TEST_TMPDIR}/mcp.json" \
    --navigator-out "${BATS_TEST_TMPDIR}/navigator.json" "${@:2}"
}

@test "installer writes MCP client configuration only for an explicit selection" {
  make_component mcp 0
  state_update mcp '.mcp_endpoints = [{name:"mitre",url:"http://192.0.2.1:3007/sse",token:"fixture"}]'
  local config="${BATS_TEST_TMPDIR}/mcp.json"

  run_install wazuh
  assert_success
  if [[ -e "${config}" ]]; then
    return 1
  fi

  run_install mcp
  assert_success
  jq -e '.mcpServers.mitre | .type == "sse" and
    .url == "http://192.0.2.1:3007/sse" and .headers.Authorization == "Bearer fixture"' "${config}"
}

@test "default install omits stale MCP deployment errors" {
  state_set mcp status failed
  state_set mcp error "previous deployment failed"

  run_install all --no-integrate
  assert_success
  jq -e '.errors == [] and any(.components[]; .name == "mcp" and .status == "failed")' \
    "${BATS_TEST_TMPDIR}/result.json"
}

use_real_integration() {
  local component="$1"
  make_component "${component}" 0
  printf '#!/usr/bin/env bash\nexec %q\n' \
    "${REPO_ROOT}/scripts/components/${component}/integrate.sh" \
    > "${COMPONENTS_DIR}/${component}/integrate.sh"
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
    .integrations == [{component:"thehive-cortex",name:"thehive-cortex-api",status:"degraded",
                       reason:"TheHive rejected or could not complete Cortex configuration"}] and
    .errors == [{component:"thehive-cortex",name:"thehive-cortex-api",phase:"integration",status:"degraded",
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
    {component:"thehive-cortex",name:"thehive-cortex-api",status:"integrated",
     reason:"TheHive Cortex connection configured"}
  ]' "${BATS_TEST_TMPDIR}/result.json"
}

@test "hard integration failure and recorded deployment failure reach the JSON" {
  make_component alpha 1
  state_set misp status failed
  state_set misp error "Database readiness timed out"

  run integrate_all alpha beta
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

@test "MISP-only run leaves an earlier failed Cortex integration out of this result" {
  mock_thehive
  state_set thehive-cortex integration.status degraded
  state_set thehive-cortex integration.reason "Earlier Cortex failure"
  use_real_integration misp
  curl() { touch "${BATS_TEST_TMPDIR}/unexpected-curl"; return 1; }
  export -f curl

  run_install misp
  assert_success
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-curl" ]]
  jq -e '.errors == [] and (.integrations | map([.component,.status])) == [["misp","skipped"]] and
    (.components[] | select(.name == "thehive-cortex") | has("integration") | not)' "${BATS_TEST_TMPDIR}/result.json"
  [[ "$(state_get thehive-cortex integration.status)" == degraded ]]

  run_install thehive-cortex --no-integrate
  assert_success
  jq -e '.integrations == [] and .errors == []' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-curl" ]]
}

@test "Wazuh skips an absent TheHive and degrades a deployed peer with missing settings" {
  use_real_integration wazuh
  pct() { touch "${BATS_TEST_TMPDIR}/unexpected-pct"; return 1; }
  export -f pct

  run_install wazuh
  assert_success
  jq -e '.errors == [] and (.integrations | map([.name,.status,.reason])) ==
    [["wazuh-thehive-webhook","skipped","TheHive is not deployed"]]' "${BATS_TEST_TMPDIR}/result.json"

  state_set thehive-cortex status deployed
  run_install wazuh
  assert_failure 4
  jq -e '.errors | map([.name,.status,.reason]) ==
    [["wazuh-thehive-webhook","degraded","TheHive connection settings are missing"]]' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-pct" ]]
}

@test "Zeek reports independent rule feed and agent outcomes" {
  use_real_integration zeek-suricata
  pct() { touch "${BATS_TEST_TMPDIR}/unexpected-pct"; return 1; }
  export -f pct

  run_install zeek-suricata
  assert_success
  jq -e '.errors == [] and (.integrations | map([.name,.status]) | sort) ==
    [["misp-suricata-rule-feed","skipped"],["zeek-wazuh-agent-forward","skipped"]]' "${BATS_TEST_TMPDIR}/result.json"

  state_set wazuh status deployed
  run_install zeek-suricata
  assert_failure 4
  jq -e '(.errors | map([.name,.status,.reason])) ==
    [["zeek-wazuh-agent-forward","degraded","Wazuh agent endpoint is missing"]] and
    any(.integrations[]; .name == "misp-suricata-rule-feed" and .status == "skipped")' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-pct" ]]
}

@test "MCP skips missing peers and records settings errors per deployed server" {
  use_real_integration mcp
  state_set mcp mcp_endpoints '[{"name":"wazuh","url":"https://192.0.2.1","token":"fixture"},{"name":"thehive","url":"https://192.0.2.2","token":"fixture"}]'
  pct() { touch "${BATS_TEST_TMPDIR}/unexpected-pct"; return 1; }
  export -f pct

  run_install mcp
  assert_success
  jq -e '.errors == [] and (.integrations | map([.name,.status]) | sort) ==
    [["thehive-mcp","skipped"],["wazuh-mcp","skipped"]]' "${BATS_TEST_TMPDIR}/result.json"

  state_set wazuh status deployed
  state_set thehive-cortex status deployed
  run_install mcp
  assert_failure 4
  jq -e '.errors | map([.name,.status,.reason]) | sort ==
    [["thehive-mcp","degraded","TheHive connection settings are missing"],
     ["wazuh-mcp","degraded","Wazuh API endpoint is missing"]]' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-pct" ]]
}

@test "dashboards degrades unrelated mount sources or targets and leaves mp0 untouched" {
  use_real_integration dashboards
  state_set zeek-suricata status deployed
  state_set zeek-suricata lxc.vmid 7001
  pct() {
    if [[ "$1" == config ]]; then
      printf 'mp0: %s,ro=1\n' "${MOCK_MOUNT}"
    else
      touch "${BATS_TEST_TMPDIR}/unexpected-pct"
      return 1
    fi
  }
  export -f pct

  local source=/var/lib/lxc/7001/rootfs/opt/zeek/logs
  local target=/opt/s3-dashboards/zeek-logs
  local mount
  export MOCK_MOUNT
  for mount in "/unrelated,mp=${target}" "${source},mp=/unrelated"; do
    MOCK_MOUNT="${mount}" run_install dashboards
    assert_failure 4
    jq -e 'any(.errors[]; .name == "zeek-logs-to-dashboards" and .status == "degraded" and
      .reason == "Dashboards mp0 does not match the Zeek log mount")' "${BATS_TEST_TMPDIR}/result.json"
  done
  MOCK_MOUNT="${source},mp=${target}" run_install dashboards
  assert_success
  jq -e '.errors == [] and any(.integrations[]; .name == "zeek-logs-to-dashboards" and
    .status == "skipped" and .reason == "Zeek log bind mount already configured")' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${BATS_TEST_TMPDIR}/unexpected-pct" ]]
}

@test "Zeek wire of a healthy MISP feed survives a degraded peer outcome" {
  use_real_integration zeek-suricata
  state_set misp status deployed
  state_set misp url https://192.0.2.5
  state_set misp api_key fixture
  state_set wazuh status deployed
  pct() {
    case "$1 $3 $4" in
      'exec -- test') return 1 ;;
      'exec -- mkdir'|'exec -- bash') return 0 ;;
      'push '*) touch "${BATS_TEST_TMPDIR}/feed-pushed" ;;
      *) return 1 ;;
    esac
  }
  export -f pct

  run_install zeek-suricata
  assert_failure 4
  [[ -e "${BATS_TEST_TMPDIR}/feed-pushed" ]]
  jq -e '(.integrations | map([.name,.status]) | sort) ==
    [["misp-suricata-rule-feed","integrated"],["zeek-wazuh-agent-forward","degraded"]]' "${BATS_TEST_TMPDIR}/result.json"
}

@test "Cortex already configured reports a skip and remains in Navigator coverage" {
  mock_thehive
  curl() {
    [[ " $* " != *" -X PUT "* ]] || return 1
    printf '%s\n' '{"servers":[{"name":"S3-CORTEX"}]}'
  }
  export -f curl

  run_install thehive-cortex
  assert_success
  jq -e '.errors == [] and any(.integrations[]; .name == "thehive-cortex-api" and
    .status == "skipped" and .reason == "TheHive Cortex connection already configured")' "${BATS_TEST_TMPDIR}/result.json"
  jq -e '.metadata[] | select(.name == "contributing_sources") | .value |
    contains("TheHive <-> Cortex API")' "${BATS_TEST_TMPDIR}/navigator.json"
}

@test "six-component install skips unreadable MCP logs and wires readable mounts" {
  local component
  for component in "${COMPONENTS_DEFAULT[@]}"; do
    make_component "${component}" 0
  done
  use_real_integration mcp
  state_set mcp mcp_endpoints '[{"name":"zeek"},{"name":"suricata"},{"name":"mitre"}]'
  state_set zeek-suricata zeek.log_dir /opt/zeek/logs
  state_set zeek-suricata suricata.eve_path /var/log/suricata/eve.json
  pct() {
    case "$1 $3 $4" in
      'exec -- test')
        case "$5" in
          -d) return 0 ;;
          -f|-r) [[ "${LOGS_MOUNTED:-0}" == 1 ]] ;;
        esac
        ;;
      'exec -- cat'|'exec -- systemctl'|'push '*) return 0 ;;
      *) return 1 ;;
    esac
  }
  export -f pct

  local components="wazuh,thehive-cortex,misp,zeek-suricata,dashboards,mcp"
  local result="${BATS_TEST_TMPDIR}/result.json"

  run_install "${components}"
  assert_success
  jq -e '[.integrations[] | select(.component == "mcp")] | sort_by(.name) |
    map([.name,.status]) == [["mitre-mcp","integrated"],["suricata-mcp","skipped"],["zeek-mcp","skipped"]]' "${result}"
  jq -e '.errors == [] and
    all(.integrations[] | select(.name == "zeek-mcp" or .name == "suricata-mcp");
        .reason == "Run the Zeek and Suricata MCP servers beside their logs; see README")' "${result}"

  LOGS_MOUNTED=1 run_install "${components}"
  assert_success
  jq -e '([.integrations[] | select(.component == "mcp" and .status == "integrated")] | length) == 3' "${result}"
}
