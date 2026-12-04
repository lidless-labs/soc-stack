#!/usr/bin/env bats
# content-guard: allow infrastructure/root-path file
# shellcheck disable=SC2030,SC2031

load helpers/load.bash

setup() {
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  # Source the orchestrator with a guard so it does not run main()
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
}

@test "parse_args sets defaults" {
  parse_args
  [[ "${OPT_COMPONENTS}" == "all" ]]
  [[ "${OPT_COMPONENTS_SET}" == "0" ]]
  [[ "${OPT_PRESET}" == "standard" ]]
  [[ "${OPT_BRIDGE}" == "vmbr0" ]]
  [[ "${OPT_IP_MODE}" == "dhcp" ]]
  [[ "${OPT_STATE_DIR}" == "/var/lib/soc-stack" ]]
  [[ "${OPT_JSON_OUT}" == "/root/soc-stack.json" ]]
  [[ "${OPT_NAVIGATOR_OUT}" == "/root/soc-stack-navigator.json" ]]
  [[ "${OPT_MCP_BIND_HOST}" == "127.0.0.1" ]]
}

@test "parse_args overrides via --components" {
  parse_args --components wazuh,misp
  [[ "${OPT_COMPONENTS}" == "wazuh,misp" ]]
  [[ "${OPT_COMPONENTS_SET}" == "1" ]]
}

@test "parse_args overrides --preset minimal" {
  parse_args --preset minimal
  [[ "${OPT_PRESET}" == "minimal" ]]
}

@test "parse_args overrides --bridge --storage" {
  parse_args --bridge vmbr1 --storage local-lvm-test
  [[ "${OPT_BRIDGE}" == "vmbr1" ]]
  [[ "${OPT_STORAGE}" == "local-lvm-test" ]]
}

@test "parse_args sets OPT_DRY_RUN=1 when --dry-run is passed" {
  parse_args --dry-run
  [[ "${OPT_DRY_RUN}" == "1" ]]
}

@test "parse_args sets OPT_FORCE=1 when --force is passed" {
  parse_args --force
  [[ "${OPT_FORCE}" == "1" ]]
}

@test "parse_args supports security output flags" {
  parse_args --include-secrets-json --mcp-bind-host 0.0.0.0
  [[ "${OPT_INCLUDE_SECRETS_JSON}" == "1" ]]
  [[ "${OPT_MCP_BIND_HOST}" == "0.0.0.0" ]]
}

@test "parse_args overrides --navigator-out" {
  parse_args --navigator-out /tmp/attack-layer.json
  [[ "${OPT_NAVIGATOR_OUT}" == "/tmp/attack-layer.json" ]]
}

@test "parse_args sets OPT_VMID_START" {
  parse_args --vmid-start 9000
  [[ "${OPT_VMID_START}" == "9000" ]]
}

@test "parse_args exits with --version" {
  run parse_args --version
  assert_success
  assert_output --partial "soc-stack"
}

@test "parse_args fails on unknown flag" {
  run parse_args --not-a-flag
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"unknown"* ]]
}

@test "parse_args fails on missing flag value" {
  run parse_args --components
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"missing value"* ]]
}

@test "validate_options rejects invalid preset" {
  parse_args --preset tiny
  run validate_options
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"invalid preset"* ]]
}

@test "validate_options rejects static mode without ip range" {
  parse_args --ip-mode static
  run validate_options
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"--ip-range"* ]]
}

@test "parse_args sets OPT_HEALTH_REPORT=1 when --health-report is passed" {
  parse_args --health-report
  [[ "${OPT_HEALTH_REPORT}" == "1" ]]
}

@test "parse_args sets OPT_HEALTH_REPORT_OUT" {
  parse_args --health-report --health-report-out /tmp/health.json
  [[ "${OPT_HEALTH_REPORT}" == "1" ]]
  [[ "${OPT_HEALTH_REPORT_OUT}" == "/tmp/health.json" ]]
}

@test "parse_args defaults OPT_HEALTH_REPORT to 0" {
  parse_args
  [[ "${OPT_HEALTH_REPORT}" == "0" ]]
}

@test "parse_args fails on missing --health-report-out value" {
  run parse_args --health-report-out
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"missing value"* ]]
}

@test "interactive picker defaults to the five core components" {
  export SOC_TEST_FORCE_TTY=1

  maybe_pick_components <<< ""

  [[ "${OPT_COMPONENTS}" == "wazuh,thehive-cortex,misp,zeek-suricata,dashboards" ]]
  [[ "${OPT_COMPONENTS_SET}" == "1" ]]
}

@test "interactive picker select-all restores the five core components" {
  export SOC_TEST_FORCE_TTY=1

  maybe_pick_components <<< $'n\na\n\n'

  [[ "${OPT_COMPONENTS}" == "wazuh,thehive-cortex,misp,zeek-suricata,dashboards" ]]
}

@test "interactive picker toggles selected components when tty is forced" {
  export SOC_TEST_FORCE_TTY=1
  OPT_NON_INTERACTIVE="0"
  OPT_COMPONENTS_SET="0"
  OPT_MANIFEST=""

  maybe_pick_components <<< $'2\n6\n\n'

  [[ "${OPT_COMPONENTS}" == "wazuh,misp,zeek-suricata,dashboards,mcp" ]]
  [[ "${OPT_COMPONENTS_SET}" == "1" ]]
}

@test "interactive picker is bypassed in non-interactive mode" {
  export SOC_TEST_FORCE_TTY=1
  OPT_NON_INTERACTIVE="1"
  OPT_COMPONENTS_SET="0"

  maybe_pick_components <<< $'2\n\n'

  [[ "${OPT_COMPONENTS}" == "all" ]]
  [[ "${OPT_COMPONENTS_SET}" == "0" ]]
}
