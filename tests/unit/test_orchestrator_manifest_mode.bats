#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
}

@test "build_manifest uses the manifest file when --manifest given" {
  local mfile="${BATS_TEST_TMPDIR}/m.json"
  cat > "${mfile}" <<'EOF'
{
  "components": ["wazuh", "misp"],
  "preset": "production",
  "network": { "bridge": "vmbr5", "storage": "fast-lvm", "ip_mode": "dhcp" },
  "vmid_start": 7000
}
EOF
  parse_args --manifest "${mfile}"
  local out
  out="$(build_manifest)"
  jq -e '.components | length == 2' <<< "${out}"
  jq -e '.components | contains(["wazuh","misp"])' <<< "${out}"
  jq -e '.preset == "production"' <<< "${out}"
  jq -e '.network.bridge == "vmbr5"' <<< "${out}"
  jq -e '.network.storage == "fast-lvm"' <<< "${out}"
  jq -e '.vmid_start == 7000' <<< "${out}"
}

@test "manifest mode + CLI flag override: flag wins for that key" {
  local mfile="${BATS_TEST_TMPDIR}/m.json"
  cat > "${mfile}" <<'EOF'
{
  "components": ["wazuh"],
  "preset": "minimal",
  "network": { "bridge": "vmbr0", "storage": "local-lvm", "ip_mode": "dhcp" }
}
EOF
  parse_args --manifest "${mfile}" --preset production
  local out
  out="$(build_manifest)"
  jq -e '.preset == "production"' <<< "${out}"   # CLI override wins
  jq -e '.components | contains(["wazuh"])' <<< "${out}"   # manifest preserved
}

write_override_manifest() {
  mfile="${BATS_TEST_TMPDIR}/overrides.json"
  jq -n --arg mode "${1:-dhcp}" '{
    components: ["wazuh"],
    preset: "production",
    network: {
      bridge: "vmbr5",
      storage: "fast-lvm",
      ip_mode: $mode,
      ip_range: "192.0.2.10/24",
      gateway: "192.0.2.1",
      vlan: "120"
    },
    vmid_start: 7000
  }' > "${mfile}"
}

build_with_flags() (
  parse_args --manifest "${mfile}" "$@" || return 1
  build_manifest
)

assert_default_override() {
  local flag="$1" value="$2" manifest_check="$3" override_check="$4"
  run build_with_flags
  assert_success
  jq -e "${manifest_check}" <<< "${output}"

  run build_with_flags "${flag}" "${value}"
  assert_success
  jq -e "${override_check}" <<< "${output}"

  run build_with_flags "${flag}=${value}"
  assert_success
  jq -e "${override_check}" <<< "${output}"
}

@test "manifest preserves explicit MCP in its component list" {
  local mfile="${BATS_TEST_TMPDIR}/mcp.json"
  printf '%s\n' '{"components":["wazuh","mcp"],"preset":"standard"}' > "${mfile}"

  run build_with_flags
  assert_success
  jq -e '.components == ["wazuh","mcp"]' <<< "${output}"
}

@test "manifest override honors explicit --components all" {
  write_override_manifest
  assert_default_override --components all '.components == ["wazuh"]' \
    '.components == ["wazuh","thehive-cortex","misp","zeek-suricata","dashboards"]'
}

@test "manifest override honors explicit --preset standard" {
  write_override_manifest
  assert_default_override --preset standard '.preset == "production"' '.preset == "standard"'
}

@test "manifest override honors explicit --bridge vmbr0" {
  write_override_manifest
  assert_default_override --bridge vmbr0 '.network.bridge == "vmbr5"' '.network.bridge == "vmbr0"'
}

@test "manifest override honors explicit --ip-mode dhcp" {
  write_override_manifest static
  source_lib network
  assert_default_override --ip-mode dhcp '.network.ip_mode == "static"' '.network.ip_mode == "dhcp"'
}

@test "manifest override honors explicit empty --ip-range" {
  write_override_manifest
  assert_default_override --ip-range "" '.network.ip_range == "192.0.2.10/24"' '.network.ip_range == ""'
}

@test "manifest override honors explicit empty --gateway" {
  write_override_manifest
  assert_default_override --gateway "" '.network.gateway == "192.0.2.1"' '.network.gateway == ""'
}

@test "manifest override honors explicit empty --vlan" {
  write_override_manifest
  assert_default_override --vlan "" '.network.vlan == "120"' '.network.vlan == ""'
}

@test "manifest override honors explicit --vmid-start 0" {
  write_override_manifest
  assert_default_override --vmid-start 0 '.vmid_start == 7000' '.vmid_start == 0'
}

@test "manifest mode rejects malformed JSON" {
  local mfile="${BATS_TEST_TMPDIR}/bad.json"
  echo '{ broken' > "${mfile}"
  parse_args --manifest "${mfile}"
  run build_manifest
  [[ "$status" -ne 0 ]]
}

@test "manifest mode rejects manifest with unknown component" {
  local mfile="${BATS_TEST_TMPDIR}/m.json"
  cat > "${mfile}" <<'EOF'
{
  "components": ["wazuh", "imaginary"],
  "preset": "standard",
  "network": { "bridge": "vmbr0", "ip_mode": "dhcp" }
}
EOF
  parse_args --manifest "${mfile}"
  run build_manifest
  [[ "$status" -ne 0 ]]
  [[ "${output}${stderr:-}" == *"imaginary"* || "${output}${stderr:-}" == *"unknown"* ]]
}
