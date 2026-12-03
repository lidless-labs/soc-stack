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
  export NODE_MAJOR_VERSION=22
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
  curl() { printf 'fixture signing key\n'; }
  gpg() {
    local output=""
    while [[ $# -gt 0 ]]; do
      [[ "$1" == -o ]] && { output="$2"; shift 2; continue; }
      shift
    done
    [[ -n "${output}" ]] || return 1
    cat > "${output}"
  }
  dpkg() { [[ "$1" == '--print-architecture' ]] && printf 'amd64\n'; }
  node() { echo v20.0.0; }
  python3() { :; }
  export -f systemctl apt-get curl gpg dpkg node python3
  sed -e "s|INSTALL_DIR=\"/opt/soc-mcp\"|INSTALL_DIR=\"${BATS_TEST_TMPDIR}/servers\"|" \
      -e "s|/etc/apt|${BATS_TEST_TMPDIR}/apt|g" \
      -e "s|/usr/share/keyrings|${BATS_TEST_TMPDIR}/usr/share/keyrings|g" \
      -e "s|/opt/mcp-proxy|${PIN_PROXY_ROOT}|g" \
      -e "s|/usr/local/bin/mcp-proxy|${BATS_TEST_TMPDIR}/mcp-proxy|g" \
      "${REPO_ROOT}/scripts/components/mcp/deploy.sh" > "${BATS_TEST_TMPDIR}/deploy.sh"
  cp "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh" "${BATS_TEST_TMPDIR}/servers.lib.sh"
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
  grep -q '^install --quiet --force-reinstall .*/mcp_proxy-0.15.0-py3-none-any.whl mcp-proxy==0.15.0$' "${PIN_CALLS}"
}


@test "pin policy catches pip3 and python module install forms" {
  local installer
  mkdir -p "${BATS_TEST_TMPDIR}/components/example"
  for installer in 'pip3' 'python -m pip' 'python3 -m pip' '/venv/bin/python3.12 -m pip'; do
    printf '%s install mcp-proxy\n' "${installer}" > "${BATS_TEST_TMPDIR}/components/example/deploy.sh"
    run check_pins "${BATS_TEST_TMPDIR}/components"
    assert_failure
    assert_output --partial 'unpinned pip install'
    printf '%s install mcp-proxy==0.15.0\n' "${installer}" > "${BATS_TEST_TMPDIR}/components/example/deploy.sh"
    run check_pins "${BATS_TEST_TMPDIR}/components"
    assert_success
  done
}

mock_deploy() {
  mock_proxy
  # All filesystem writes stay in the fixture tree; no live services or clones.
  sed -i -e "s|/etc/soc-mcp|${BATS_TEST_TMPDIR}/env|g" \
    -e "s|/etc/systemd/system|${BATS_TEST_TMPDIR}/units|g" "${BATS_TEST_TMPDIR}/deploy.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/units"
  systemctl() { :; }
  node() { echo v22.0.0; }
  hostname() { echo "${PIN_ENDPOINT_IP:-192.0.2.10}"; }
  git() {
    if [[ "$1" == clone ]]; then mkdir -p "${@: -1}/.git"; fi
  }
  npm() { :; }
  openssl() { echo fixture-token; }
  export -f systemctl node hostname git npm openssl
  cat > "${BATS_TEST_TMPDIR}/mcp-proxy" <<'PROXY'
#!/usr/bin/env bash
printf '%s\n' "${PIN_INSTALLED_VERSION:-mcp-proxy 0.15.0}"
exit "${PIN_VERSION_EXIT:-0}"
PROXY
  chmod +x "${BATS_TEST_TMPDIR}/mcp-proxy"
}

@test "generated wildcard units allow only the endpoint Host with deferred port" {
  mock_deploy
  local bind expected
  for bind in 0.0.0.0 ::; do
    export SOC_MCP_BIND_HOST="${bind}"
    export PIN_ENDPOINT_IP=192.0.2.10
    [[ "${bind}" != :: ]] || export PIN_ENDPOINT_IP=2001:db8::10
    expected="${PIN_ENDPOINT_IP}"
    [[ "${bind}" != :: ]] || expected="[${expected}]"
    run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
    assert_success
    run cat "${BATS_TEST_TMPDIR}/units/soc-mcp-wazuh.service"
    assert_output --partial "--port \${PORT} --host ${bind} --allowed-host \"${expected}:\${PORT}\" -- /usr/bin/node dist/mcp-bin.js"
    jq -e --arg url "http://${expected}:3001/sse" '.mcp_endpoints[0].url == $url' "${SOC_STATE_DIR}/state/mcp.json"
    [[ ! -e "${PIN_CALLS}" ]]
  done
}

@test "generated concrete units keep DNS rebinding defaults without extra Host allowances" {
  mock_deploy
  local bind
  for bind in 127.0.0.1 2001:db8::10; do
    export SOC_MCP_BIND_HOST="${bind}"
    run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
    assert_success
    run cat "${BATS_TEST_TMPDIR}/units/soc-mcp-wazuh.service"
    assert_output --partial "--port \${PORT} --host ${bind} -- /usr/bin/node dist/mcp-bin.js"
    [[ "${output}" != *--allowed-host* ]]
  done
}

@test "active services still reinstall verified proxy on wrong version or failed lookup" {
  mock_deploy
  local version fixture_hash
  fixture_hash="$(sha256sum "${PIN_PROXY_FIXTURE}" | awk '{print $1}')"
  sed -i -E "s/readonly MCP_PROXY_SHA256=\"[0-9a-f]+\"/readonly MCP_PROXY_SHA256=\"${fixture_hash}\"/" "${BATS_TEST_TMPDIR}/deploy.sh"
  for version in 'mcp-proxy 0.14.0' 'mcp-proxy 0.15.0'; do
    export PIN_INSTALLED_VERSION="${version}"
    export PIN_VERSION_EXIT=0
    [[ "${version}" != 'mcp-proxy 0.15.0' ]] || export PIN_VERSION_EXIT=1
    rm -f "${PIN_CALLS}"
    run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
    assert_failure
    grep -q '^download .*mcp-proxy==0.15.0' "${PIN_CALLS}"
    grep -q '^install --quiet --force-reinstall .*/mcp_proxy-0.15.0-py3-none-any.whl mcp-proxy==0.15.0$' "${PIN_CALLS}"
  done
}

@test "SSE assertion requires 401 without a valid bearer token and 200 with it" {
  local fixture="${BATS_TEST_TMPDIR}/result.json"
  jq -n '{components:[{name:"mcp",status:"deployed",host_ip:"192.0.2.10",mcp_endpoints:[range(3001;3010)|{name:(tostring),url:("http://192.0.2.10:"+tostring+"/sse"),token:"fixture"}]}]}' > "${fixture}"
  # Mock curl: report PIN_ANON for no Authorization header, PIN_WRONG for a wrong
  # token and PIN_GOOD for the recorded token. A 200 mimics SSE's streaming timeout.
  curl() {
    local code="${PIN_ANON}" header
    while (( $# )); do
      if [[ "$1" == --header && "${2:-}" == @- ]]; then
        IFS= read -r header
        case "${header}" in
          "Authorization: Bearer fixture") code="${PIN_GOOD}" ;;
          "Authorization: Bearer "*) code="${PIN_WRONG}" ;;
        esac
        break
      fi
      shift
    done
    printf '%s' "${code}"
    [[ "${code}" != 200 ]] || return 28
  }
  sleep() { :; }
  export -f curl sleep
  local case anon wrong good
  for case in "401 401 200 pass" "200 200 200 fail" "200 401 200 fail" "401 200 200 fail" "401 401 421 fail" "401 401 500 fail" "000 000 000 fail"; do
    read -r anon wrong good expect <<< "${case}"
    export PIN_ANON="${anon}" PIN_WRONG="${wrong}" PIN_GOOD="${good}"
    run command bash "${REPO_ROOT}/tests/integration/assert-mcp.sh" "${fixture}"
    if [[ "${expect}" == pass ]]; then assert_success; else assert_failure; fi
  done
}
