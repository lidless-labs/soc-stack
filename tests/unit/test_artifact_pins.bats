#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export PIN_CALLS="${BATS_TEST_TMPDIR}/calls"
  export PIN_FIXTURE="${REPO_ROOT}/tests/unit/fixtures/artifact-pins/wazuh-install.sh"
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/state"
  mkdir -p "${SOC_STATE_DIR}/state"
}

check_pins() {
  python3 "${REPO_ROOT}/tests/unit/helpers/check-deploy-pins.py" "$1"
}

@test "component artifacts have digest pins and exact proxy version" {
  run check_pins "${REPO_ROOT}/scripts/components"
  assert_success
}

@test "pin policy rejects a reintroduced floating image tag" {
  mkdir -p "${BATS_TEST_TMPDIR}/components/example"
  printf '    image: redis:latest\n' > "${BATS_TEST_TMPDIR}/components/example/deploy.sh"
  run check_pins "${BATS_TEST_TMPDIR}/components"
  assert_failure
  assert_output --partial 'floating latest tag'
}

@test "pin policy rejects version-only images and unpinned pip installs" {
  mkdir -p "${BATS_TEST_TMPDIR}/components/example"
  printf '    image: redis:7\npip install mcp-proxy\n' > "${BATS_TEST_TMPDIR}/components/example/deploy.sh"
  run check_pins "${BATS_TEST_TMPDIR}/components"
  assert_failure
  assert_output --partial 'container image needs a digest'
  assert_output --partial 'unpinned pip install'
}

mock_wazuh() {
  systemctl() { return 1; }
  apt-get() { :; }
  cd() { builtin cd "${BATS_TEST_TMPDIR}"; }
  curl() {
    local out=""
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == -o ]]; then out="$2"; shift; fi
      shift
    done
    [[ -n "${out}" ]] || return 1
    cp "${PIN_FIXTURE}" "${out}"
  }
  bash() {
    [[ -f "$(dirname "$1")/config.yml" ]] || return 79
    echo executed >> "${PIN_CALLS}"
    return 78
  }
  export -f systemctl apt-get cd curl bash
  export BATS_TEST_TMPDIR
}

@test "tampered Wazuh fixture fails before any installer invocation" {
  mock_wazuh
  run command bash "${REPO_ROOT}/scripts/components/wazuh/deploy.sh"
  assert_failure
  assert_output --partial 'Wazuh 4.9.2 installer SHA-256 mismatch; refusing execution'
  [[ ! -e "${PIN_CALLS}" ]]
  jq -e '.status == "failed"' "${SOC_STATE_DIR}/state/wazuh.json"
}

@test "matching Wazuh fixture passes checksum gate before mocked execution" {
  mock_wazuh
  local fixture_hash
  fixture_hash="$(sha256sum "${PIN_FIXTURE}" | awk '{print $1}')"
  sed -E "s/readonly WAZUH_INSTALL_SHA256=\"[0-9a-f]*\"/readonly WAZUH_INSTALL_SHA256=\"${fixture_hash}\"/" \
    "${REPO_ROOT}/scripts/components/wazuh/deploy.sh" > "${BATS_TEST_TMPDIR}/deploy.sh"
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  [[ "$(cat "${PIN_CALLS}")" == executed ]]
}

mock_proxy() {
  export PIN_PROXY_ROOT="${BATS_TEST_TMPDIR}/proxy"
  export PIN_PROXY_FIXTURE="${REPO_ROOT}/tests/unit/fixtures/artifact-pins/mcp_proxy-0.15.0-py3-none-any.whl"
  mkdir -p "${PIN_PROXY_ROOT}/bin"
  cat > "${PIN_PROXY_ROOT}/bin/pip" <<'PIP'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${PIN_CALLS}"
if [[ "$1" == download ]]; then
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == --dest ]]; then cp "${PIN_PROXY_FIXTURE}" "$2/mcp_proxy-0.15.0-py3-none-any.whl"; break; fi
    shift
  done
else
  exit 78
fi
PIP
  chmod +x "${PIN_PROXY_ROOT}/bin/pip"
  systemctl() { return 1; }
  apt-get() { :; }
  curl() { :; }
  node() { echo v20.0.0; }
  python3() { :; }
  export -f systemctl apt-get curl node python3
  sed -e "s|INSTALL_DIR=\"/opt/soc-mcp\"|INSTALL_DIR=\"${BATS_TEST_TMPDIR}/servers\"|" \
      -e "s|/opt/mcp-proxy|${PIN_PROXY_ROOT}|g" \
      -e "s|/usr/local/bin/mcp-proxy|${BATS_TEST_TMPDIR}/mcp-proxy|g" \
      "${REPO_ROOT}/scripts/components/mcp/deploy.sh" > "${BATS_TEST_TMPDIR}/deploy.sh"
}

@test "tampered proxy wheel is rejected before pip install" {
  mock_proxy
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'SHA-256 mismatch; refusing installation'
  grep -q 'mcp-proxy==0.15.0' "${PIN_CALLS}"
  ! grep -q '^install' "${PIN_CALLS}"
  jq -e '.status == "failed"' "${SOC_STATE_DIR}/state/mcp.json"
}

@test "matching proxy wheel reaches only the mocked local-wheel install" {
  mock_proxy
  local fixture_hash
  fixture_hash="$(sha256sum "${PIN_PROXY_FIXTURE}" | awk '{print $1}')"
  sed -i -E "s/readonly MCP_PROXY_SHA256=\"[0-9a-f]+\"/readonly MCP_PROXY_SHA256=\"${fixture_hash}\"/" "${BATS_TEST_TMPDIR}/deploy.sh"
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  grep -q '^install --quiet .*/mcp_proxy-0.15.0-py3-none-any.whl mcp-proxy==0.15.0$' "${PIN_CALLS}"
}

@test "proxy unit uses the effective host and port options" {
  grep -F 'ExecStart=/usr/local/bin/mcp-proxy --port \${PORT} --host ${SOC_MCP_BIND_HOST} -- /usr/bin/node' \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh"
}
