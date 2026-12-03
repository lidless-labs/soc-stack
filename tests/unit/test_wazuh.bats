#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/soc"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export WAZUH_TEST_DIR="${BATS_TEST_TMPDIR}/manager"
  export CALLS="${BATS_TEST_TMPDIR}/calls"
  mkdir -p "${SOC_STATE_DIR}/state" "${TMPDIR}" "${WAZUH_TEST_DIR}"
}

mock_deploy() {
  systemctl() { [[ "$1" == is-active ]] && { [[ "${ALREADY_RUNNING:-0}" == 1 ]] || [[ -f "${WAZUH_TEST_DIR}/installed" ]]; }; }
  apt-get() { :; }
  hostname() { printf '192.0.2.10\n'; }
  sha256sum() { [[ "$1" == --check ]] && cat >/dev/null; }
  bash() { [[ "$*" != *--wazuh-dashboard* ]] || touch "${WAZUH_TEST_DIR}/installed"; }
  curl() {
    if [[ "$1" == -fsSL ]]; then
      touch -- "$4"
      return
    fi
    local header expected
    IFS= read -r header || return 79
    case "${*: -1}" in
      *:55000/security/user/authenticate)
        printf 'api-auth\n' >> "${CALLS}"
        expected="$(printf 'wazuh:api-fixture' | base64 -w0)"
        [[ "${header}" == "Authorization: Basic ${expected}" ]] || return 79
        [[ "${DENY_API:-0}" == 0 ]] || return 22
        printf '{"data":{"token":"fixture"},"error":0}\n'
        ;;
      *:9200/)
        printf 'indexer-auth\n' >> "${CALLS}"
        expected="$(printf 'admin:dashboard-fixture' | base64 -w0)"
        [[ "${header}" == "Authorization: Basic ${expected}" ]]
        ;;
      *) return 79 ;;
    esac
  }
  export -f systemctl apt-get hostname sha256sum bash curl
  # Redirect the standalone deploy script's work and extraction paths into the fixture.
  sed -e 's|cd /root|cd "${WAZUH_TEST_DIR}"|' \
      -e 's|/tmp/wazuh-install-files/|"${TMPDIR}"/wazuh-install-files/|g' \
      -e 's| -C /tmp/| -C "${TMPDIR}"|' \
      "${REPO_ROOT}/scripts/components/wazuh/deploy.sh" > "${BATS_TEST_TMPDIR}/deploy.sh"
}

password_archive() {
  mkdir -p "${BATS_TEST_TMPDIR}/wazuh-install-files"
  cat > "${BATS_TEST_TMPDIR}/wazuh-install-files/wazuh-passwords.txt"
  tar -cf "${WAZUH_TEST_DIR}/wazuh-install-files.tar" -C "${BATS_TEST_TMPDIR}" wazuh-install-files
}

valid_password_archive() {
  password_archive <<'PASSWORDS'
  indexer_username: 'admin'
  indexer_password: 'dashboard-fixture'
  api_username: 'wazuh'
  api_password: 'api-fixture'
PASSWORDS
}

@test "Wazuh fails deployment when the archive lacks the admin password" {
  mock_deploy
  password_archive <<'PASSWORDS'
  indexer_username: 'admin'
  indexer_password: ''
  api_username: 'wazuh'
  api_password: 'api-fixture'
PASSWORDS
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Wazuh dashboard admin password is missing'
  jq -e '.status == "failed"' "${SOC_STATE_DIR}/state/wazuh.json"
  [[ ! -e "${SOC_STATE_DIR}/secrets/wazuh-admin.txt" ]]
  [[ ! -e "${TMPDIR}/wazuh-install-files" ]]
}

@test "Wazuh fails deployment when the API rejects the extracted credential" {
  mock_deploy
  valid_password_archive
  export DENY_API=1
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Wazuh API authentication failed'
  [[ "$(cat "${CALLS}")" == api-auth ]]
  jq -e '.status == "failed"' "${SOC_STATE_DIR}/state/wazuh.json"
  [[ ! -e "${TMPDIR}/wazuh-install-files" ]]
  [[ "${output}" != *api-fixture* && "${output}" != *dashboard-fixture* ]]
}

@test "Wazuh publishes separate verified credentials without extracting files to disk" {
  mock_deploy
  valid_password_archive
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_success
  jq -e '.status == "deployed"
    and .credentials == {user: "admin", password: "dashboard-fixture"}
    and .api_credentials == {user: "wazuh", password: "api-fixture"}' "${SOC_STATE_DIR}/state/wazuh.json"
  [[ "$(cat "${CALLS}")" == $'api-auth\nindexer-auth' ]]
  [[ "$(stat -c %a "${SOC_STATE_DIR}/secrets/wazuh-api.txt")" == 600 ]]
  [[ "$(stat -c %a "${SOC_STATE_DIR}/state/wazuh.json")" == 600 ]]
  [[ ! -e "${TMPDIR}/wazuh-install-files" ]]
  [[ "${output}" != *api-fixture* && "${output}" != *dashboard-fixture* ]]
}

@test "Wazuh revalidates saved API credentials when refreshing running services" {
  mock_deploy
  export ALREADY_RUNNING=1 DENY_API=1
  mkdir "${SOC_STATE_DIR}/secrets"
  printf %s 'dashboard-fixture' > "${SOC_STATE_DIR}/secrets/wazuh-admin.txt"
  printf %s 'api-fixture' > "${SOC_STATE_DIR}/secrets/wazuh-api.txt"
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Wazuh API authentication failed'
  jq -e '.status == "failed"' "${SOC_STATE_DIR}/state/wazuh.json"
}

mock_agent() {
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":100},"agent_endpoint":"192.0.2.10:1515"}' > "${SOC_STATE_DIR}/state/wazuh.json"
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":101}}' > "${SOC_STATE_DIR}/state/zeek-suricata.json"
  mkdir -p "${BATS_TEST_TMPDIR}/apt"
  cat > "${BATS_TEST_TMPDIR}/ossec.conf" <<'XML'
<ossec_config>
  <client><server>
    <address>192.0.2.10</address>
    <port>1514</port>
  </server></client>
</ossec_config>
<ossec_config>
  <localfile><location>/opt/zeek/logs/current/conn.log</location></localfile>
</ossec_config>
XML
  export AGENT_TEST_DIR="${BATS_TEST_TMPDIR}"
  curl() { printf 'fixture signing key\n'; }
  gpg() { cat >/dev/null; }
  apt-get() {
    printf 'apt-get %s\n' "$*" >> "${CALLS}"
    if [[ "$1" == install ]]; then
      [[ "${FAIL_STEP:-}" != install ]] || return 1
      printf '%s' "${*: -1}" > "${AGENT_TEST_DIR}/package"
    fi
  }
  apt-mark() { printf 'apt-mark %s\n' "$*" >> "${CALLS}"; }
  systemctl() {
    printf 'systemctl %s\n' "$*" >> "${CALLS}"
    [[ "${FAIL_STEP:-}" != start ]]
  }
  dpkg-query() {
    [[ -f "${AGENT_TEST_DIR}/package" ]] || return 1
    printf 'installed %s' "$(sed 's/^wazuh-agent=//' "${AGENT_TEST_DIR}/package")"
  }
  sleep() { :; }
  pct() {
    [[ "$1 $2 $3" == 'exec 101 --' ]] || return 79
    shift 3
    case "$1" in
      test) return 1 ;;
      grep)
        # Zeek inputs are already configured. The connection check is separate.
        [[ "$2" != -Fxq || "${AGENT_STATUS:-connected}" == connected ]]
        ;;
      dpkg-query|apt-mark|systemctl) "$@" ;;
      python3)
        [[ "$2 $3" == '- /var/ossec/etc/ossec.conf' ]] || return 79
        python3 - "${AGENT_TEST_DIR}/ossec.conf" "${@:4}"
        ;;
      bash)
        shift
        local flags="$1" remote
        if [[ "$1" == -c ]]; then
          remote="$2"
          shift 2
        else
          [[ "$2 $3 $4" == "pipefail -c "* ]] || return 79
          remote="$4"
          shift 4
        fi
        remote="${remote//\/etc\/apt\/sources.list.d/${AGENT_TEST_DIR}/apt}"
        if [[ "${flags}" == -c ]]; then
          command bash -c "${remote}" "$@"
        else
          command bash "${flags}" pipefail -c "${remote}" "$@"
        fi
        ;;
      /var/ossec/bin/wazuh-control) printf 'wazuh-agentd is running...\n' ;;
      ss)
        [[ "$*" == 'ss -Htnp state established dst 192.0.2.10 and dport = :1514' ]] || return 79
        printf 'socket checked\n' >> "${CALLS}"
        if [[ "${AGENT_PEER:-expected}" == expected ]]; then
          printf '0 0 192.0.2.11:45678 192.0.2.10:1514 users:(("wazuh-agentd",pid=123,fd=4))\n'
        fi
        ;;
      *) return 79 ;;
    esac
  }
  export -f pct curl gpg apt-get apt-mark systemctl dpkg-query sleep
}

run_agent() {
  run command bash "${REPO_ROOT}/scripts/components/zeek-suricata/integrate.sh"
}

@test "Zeek installs and holds the Wazuh agent at the manager pin" {
  mock_agent
  run_agent
  assert_success
  grep -Fxq 'apt-get install -y -qq wazuh-agent=4.9.2-1' "${CALLS}"
  grep -Fxq 'apt-mark hold wazuh-agent' "${CALLS}"
}

@test "Zeek reports Wazuh agent install failures" {
  mock_agent
  export FAIL_STEP=install
  run_agent
  assert_failure
  assert_output --partial 'Wazuh agent installation failed'
  ! grep -q '^systemctl' "${CALLS}"
}

@test "Zeek reports Wazuh agent start failures" {
  mock_agent
  export FAIL_STEP=start
  run_agent
  assert_failure
  assert_output --partial 'Wazuh agent failed to start'
}

@test "Zeek reports a running agent that never connects" {
  mock_agent
  export AGENT_STATUS=disconnected
  run_agent
  assert_failure
  assert_output --partial 'Wazuh agent did not connect'
}

@test "Zeek reruns start and verify the pinned agent without reinstalling" {
  mock_agent
  printf '4.9.2-1' > "${AGENT_TEST_DIR}/package"
  run_agent
  assert_success
  grep -Fxq 'systemctl enable --now wazuh-agent' "${CALLS}"
  ! grep -q '^apt-get' "${CALLS}"
}

@test "Zeek rerun reports integrated after verifying the existing agent connection" {
  mock_agent
  printf '4.9.2-1' > "${AGENT_TEST_DIR}/package"
  cp "${AGENT_TEST_DIR}/ossec.conf" "${AGENT_TEST_DIR}/original.conf"

  run_agent
  assert_success
  grep -Fxq 'socket checked' "${CALLS}"
  ! grep -Eq '^apt-get|^systemctl restart' "${CALLS}"
  cmp "${AGENT_TEST_DIR}/ossec.conf" "${AGENT_TEST_DIR}/original.conf"
  jq -e '.integration.outcomes["zeek-wazuh-agent-forward"].status == "integrated"' \
    "${SOC_STATE_DIR}/state/zeek-suricata.json"
}

@test "Zeek rerun degrades when the connected agent has no socket to the expected manager" {
  mock_agent
  printf '4.9.2-1' > "${AGENT_TEST_DIR}/package"
  export AGENT_PEER=other

  run_agent
  assert_failure 1
  grep -Fxq 'socket checked' "${CALLS}"
  ! grep -Eq '^apt-get|^systemctl restart' "${CALLS}"
  jq -e '.integration.outcomes["zeek-wazuh-agent-forward"].status == "degraded"' \
    "${SOC_STATE_DIR}/state/zeek-suricata.json"
}

@test "Zeek rejects a connected pinned agent configured for a different manager" {
  mock_agent
  printf '4.9.2-1' > "${AGENT_TEST_DIR}/package"
  sed -i 's/192[.]0[.]2[.]10/192.0.2.11/' "${AGENT_TEST_DIR}/ossec.conf"
  run_agent
  assert_failure
  assert_output --partial 'expected 192.0.2.10, found 192.0.2.11'
  [[ "${output}" != *'Zeek log forwarding configured'* ]]
}

@test "Zeek reports a preexisting agent at a different version" {
  mock_agent
  printf '4.10.0-1' > "${AGENT_TEST_DIR}/package"
  run_agent
  assert_failure
  assert_output --partial 'Wazuh agent version mismatch'
  [[ ! -e "${CALLS}" ]]
}

mock_thehive() {
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":100}}' > "${SOC_STATE_DIR}/state/wazuh.json"
  printf '%s\n' '{"status":"deployed","thehive":{"url":"http://192.0.2.20:9000","api_key":"fixture-key"}}' > "${SOC_STATE_DIR}/state/thehive-cortex.json"
  pct() {
    case "$1" in
      push)
        printf '%s\n' "$3" > "${CALLS}"
        stat -c %a "$3" >> "${CALLS}"
        printf '%s\n' "${*:5}" >> "${CALLS}"
        [[ "${DENY_PUSH:-0}" == 0 ]]
        ;;
      exec) : ;;
      *) return 79 ;;
    esac
  }
  export -f pct
}

@test "TheHive webhook script is private at push and cleaned up on success" {
  mock_thehive
  run command bash "${REPO_ROOT}/scripts/components/wazuh/integrate.sh"
  assert_success
  local path mode
  { read -r path; read -r mode; } < "${CALLS}"
  [[ "${mode}" == 600 ]]
  grep -Fxq -- "--perms 0600" "${CALLS}"
  [[ "${path}" != "${TMPDIR}/custom-thehive.py" && ! -e "${path}" ]]
}

@test "TheHive webhook script is private at push and cleaned up on failure" {
  mock_thehive
  export DENY_PUSH=1
  run command bash "${REPO_ROOT}/scripts/components/wazuh/integrate.sh"
  assert_failure
  local path mode
  { read -r path; read -r mode; } < "${CALLS}"
  [[ "${mode}" == 600 ]]
  grep -Fxq -- "--perms 0600" "${CALLS}"
  [[ "${path}" != "${TMPDIR}/custom-thehive.py" && ! -e "${path}" ]]
  jq -e '.integration.outcomes["wazuh-thehive-webhook"].status == "degraded"' \
    "${SOC_STATE_DIR}/state/wazuh.json"
}

mock_mcp() {
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":102},"mcp_endpoints":[{"name":"wazuh"}]}' > "${SOC_STATE_DIR}/state/mcp.json"
  export MCP_EVENTS="${BATS_TEST_TMPDIR}/events"
  pct() {
    case "$1 $2 $3 $4" in
      'exec 100 -- bash')
        [[ "$5 $6 $7" == '-s -- --read-api-password' ]] || return 79
        sed 's|^  cd /root$|  cd "${WAZUH_TEST_DIR}"|' |
          command bash -s -- --read-api-password
        ;;
      'exec 102 -- curl')
        local header expected
        IFS= read -r header || return 79
        expected="$(printf 'wazuh:api-fixture' | base64 -w0)"
        [[ "${header}" == "Authorization: Basic ${expected}" ]] || return 79
        [[ "${*: -1}" == https://192.0.2.10:55000/security/user/authenticate ]] || return 79
        printf 'api-auth\n' >> "${MCP_EVENTS}"
        [[ "${DENY_API:-0}" == 0 ]] || return 22
        printf '{"data":{"token":"fixture"},"error":0}\n'
        ;;
      'exec 102 -- cat')
        printf 'WAZUH_PASSWORD=old-fixture\n'
        ;;
      'exec 102 -- '*) : ;;
      'push 102 '*)
        printf 'push %s %s\n' "$(stat -c %a "$3")" "${*:5}" >> "${MCP_EVENTS}"
        cp "$3" "${CALLS}"
        ;;
      *) return 79 ;;
    esac
  }
  grep() {
    if [[ "$1" == -v ]]; then
      # The redirect is open, and grep has yet to write the retained contents.
      printf 'rewrite %s\n' "$(stat -Lc %a /proc/self/fd/1)" >> "${MCP_EVENTS}"
    fi
    command grep "$@"
  }
  export -f pct grep
}

write_mcp_wazuh_state() {
  cat > "${SOC_STATE_DIR}/state/wazuh.json" <<'JSON'
{"status":"deployed","lxc":{"vmid":100},"api_url":"https://192.0.2.10:55000","credentials":{"user":"admin","password":"dashboard-fixture"}}
JSON
  if [[ "${1:-}" == api ]]; then
    local updated
    updated="$(jq '.api_credentials = {user: "wazuh", password: "api-fixture"}' "${SOC_STATE_DIR}/state/wazuh.json")"
    printf '%s\n' "${updated}" > "${SOC_STATE_DIR}/state/wazuh.json"
  fi
}

run_mcp() {
  run command bash "${REPO_ROOT}/scripts/components/mcp/integrate.sh"
}

@test "MCP uses private Wazuh environment staging and push under umask 0022 and 0002" {
  mock_mcp
  write_mcp_wazuh_state api
  for mask in 0022 0002; do
    umask "${mask}"
    : > "${MCP_EVENTS}"
    run_mcp
    assert_success
    assert_output --partial 'wired wazuh-mcp'
    grep -Fxq 'WAZUH_USER=wazuh' "${CALLS}"
    grep -Fxq 'WAZUH_PASSWORD=api-fixture' "${CALLS}"
    ! grep -Fq 'old-fixture' "${CALLS}"
    [[ "$(cat "${MCP_EVENTS}")" == $'api-auth\nrewrite 600\npush 600 --perms 0600' ]]
  done
}

@test "MCP migrates legacy Wazuh state from the archive and authenticates before pushing" {
  mock_mcp
  write_mcp_wazuh_state
  valid_password_archive
  run_mcp
  assert_success
  assert_output --partial 'wired wazuh-mcp'
  jq -e '.api_credentials == {user:"wazuh", password:"api-fixture"}
    and .lxc.vmid == 100 and .credentials.password == "dashboard-fixture"' "${SOC_STATE_DIR}/state/wazuh.json"
  [[ "$(stat -c %a "${SOC_STATE_DIR}/state/wazuh.json")" == 600 ]]
  grep -Fxq 'WAZUH_USER=wazuh' "${CALLS}"
  grep -Fxq 'WAZUH_PASSWORD=api-fixture' "${CALLS}"
  [[ "$(head -n 1 "${MCP_EVENTS}")" == api-auth ]]
}

@test "MCP fails legacy Wazuh wiring when the API credential cannot be recovered" {
  mock_mcp
  write_mcp_wazuh_state
  run_mcp
  assert_failure
  assert_output --partial 'could not recover Wazuh API credentials'
  [[ "${output}" != *'wired wazuh-mcp'* && ! -e "${CALLS}" ]]
}

@test "MCP fails legacy Wazuh wiring without saving credentials when API auth is rejected" {
  mock_mcp
  write_mcp_wazuh_state
  valid_password_archive
  export DENY_API=1
  run_mcp
  assert_failure
  assert_output --partial 'Wazuh API authentication failed'
  [[ "${output}" != *'wired wazuh-mcp'* && ! -e "${CALLS}" ]]
  jq -e 'has("api_credentials") | not' "${SOC_STATE_DIR}/state/wazuh.json"
}

@test "MCP rechecks saved Wazuh API credentials before wiring" {
  mock_mcp
  write_mcp_wazuh_state api
  export DENY_API=1
  run_mcp
  assert_failure
  assert_output --partial 'Wazuh API authentication failed'
  [[ "${output}" != *'wired wazuh-mcp'* && ! -e "${CALLS}" ]]
}

@test "Suricata uses private staging and transfer modes for MISP rules" {
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":101}}' > "${SOC_STATE_DIR}/state/zeek-suricata.json"
  printf '%s\n' '{"status":"deployed","url":"http://192.0.2.20","api_key":"fixture-key"}' > "${SOC_STATE_DIR}/state/misp.json"
  pct() {
    case "$1 $2 $3 $4" in
      'exec 101 -- test') return 1 ;;
      'exec 101 -- '*) : ;;
      'push 101 '*)
        printf '%s %s\n' "$(stat -c %a "$3")" "${*:5}" > "${CALLS}"
        ;;
      *) return 79 ;;
    esac
  }
  export -f pct
  run_agent
  assert_success
  [[ "$(cat "${CALLS}")" == '600 --perms 0600' ]]
}

@test "Wazuh recovers the API credential from the archive on an older install" {
  mock_deploy
  export ALREADY_RUNNING=1
  valid_password_archive
  mkdir "${SOC_STATE_DIR}/secrets"
  printf %s 'dashboard-fixture' > "${SOC_STATE_DIR}/secrets/wazuh-admin.txt"
  run command bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_success
  jq -e '.status == "deployed" and .api_credentials.user == "wazuh"' "${SOC_STATE_DIR}/state/wazuh.json"
  [[ "$(cat "${CALLS}")" == $'api-auth\nindexer-auth' ]]
}
