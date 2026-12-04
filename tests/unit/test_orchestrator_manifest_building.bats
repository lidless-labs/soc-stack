#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/var/lib/soc-stack"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  export SOC_SECRETS_DIR="${SOC_STATE_DIR}/secrets"
  mkdir -p "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
}

@test "build_manifest with --components all selects the five default components" {
  parse_args --components all
  local manifest
  manifest="$(build_manifest)"
  jq -e '.components == ["wazuh","thehive-cortex","misp","zeek-suricata","dashboards"]' <<< "${manifest}"
}

@test "build_manifest accepts explicit MCP in --components" {
  parse_args --components mcp
  local manifest
  manifest="$(build_manifest)"
  jq -e '.components == ["mcp"]' <<< "${manifest}"

  parse_args --components wazuh,mcp
  manifest="$(build_manifest)"
  jq -e '.components == ["wazuh","mcp"]' <<< "${manifest}"
}

@test "expand_components CSV preserves order" {
  run expand_components "misp,wazuh"
  assert_success
  assert_output "misp wazuh"
}

@test "build_manifest produces JSON matching flags" {
  parse_args --components wazuh --preset minimal --bridge vmbr-test --vmid-start 9000
  local out
  out="$(build_manifest)"
  jq -e '.components[0] == "wazuh"' <<< "${out}"
  jq -e '.preset == "minimal"' <<< "${out}"
  jq -e '.network.bridge == "vmbr-test"' <<< "${out}"
  jq -e '.vmid_start == 9000' <<< "${out}"
}

@test "build_manifest rejects unknown component" {
  parse_args --components imaginary-component
  run build_manifest
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"unknown"* ]]
}

@test "build_manifest rejects duplicate components" {
  parse_args --components wazuh,wazuh
  run build_manifest
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"duplicate"* ]]
}

@test "build_manifest rejects empty component list" {
  parse_args --components ""
  run build_manifest
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"component"* ]]
}

@test "deploy_one uses the supplied static IP offset in dry-run" {
  parse_args \
    --components wazuh,misp \
    --storage mock-pool \
    --ip-mode static \
    --ip-range 198.51.100.10/24 \
    --gateway 198.51.100.1 \
    --dry-run \
    --state-dir "${SOC_STATE_DIR}" \
    --log-file "${SOC_LOG_FILE}"
  source_libs
  local manifest
  manifest="$(build_manifest)"

  local template="local:vztmpl/ubuntu-22.04-standard_22.04-2_amd64.tar.zst"
  deploy_one misp "${manifest}" 1 template

  grep -q "ip=198.51.100.11/24" "${SOC_LOG_FILE}"
}

@test "dependency warnings are recorded for selected-only degraded mode" {
  parse_args --components mcp --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"
  source_libs

  plan_dependency_warnings mcp

  [[ "${#SOC_WARNINGS[@]}" -ge 4 ]]
  [[ "$(warnings_json)" == *"mcp selected without wazuh"* ]]
}

@test "deploy_one secures state and secret directories before private pulls" {
  parse_args --components wazuh --storage mock-pool --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"
  source_libs
  local manifest
  manifest="$(build_manifest)"
  chmod 0755 "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"
  export PULLS="${BATS_TEST_TMPDIR}/pulls"
  next_vmid() { printf '100\n'; }
  lxc_create() { :; }
  lxc_start() { :; }
  lxc_wait_network() { :; }
  lxc_push_script() { :; }
  lxc_ip() { printf '192.0.2.10\n'; }
  pct() {
    case "$1" in
      exec)
        case "$4 ${5:-}" in
          'bash -c') printf '%s\n' 'wazuh-fixture.txt' ;;
          'chpasswd ') IFS= read -r _ ;;
        esac
        ;;
      pull)
        printf '%s %s %s %s\n' "${3##*/}" "$(stat -c %a "${SOC_STATE_DIR}/state")" \
          "$(stat -c %a "${SOC_SECRETS_DIR}")" "${*:5}" >> "${PULLS}"
        printf '{}\n' > "$4"
        ;;
      *) return 79 ;;
    esac
  }
  local template='fixture-template'
  run deploy_one wazuh "${manifest}" 0 template
  assert_success
  [[ "$(cat "${PULLS}")" == $'wazuh.json 700 700 --perms 0600\nwazuh-fixture.txt 700 700 --perms 0600' ]]
  [[ "$(stat -c %a "${SOC_SECRETS_DIR}/wazuh-fixture.txt")" == 600 ]]
}
