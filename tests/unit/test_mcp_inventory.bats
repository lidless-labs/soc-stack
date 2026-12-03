#!/usr/bin/env bats

load helpers/load.bash

# Read only the shared inventory. Sourcing deploy.sh would provision services.
@test "MCP inventory uses canonical URLs and full commit pins" {
  local inventory name repo ref port env_keys entry_point
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh")"
  [[ -n "${inventory}" ]]
  eval "${inventory}"
  [[ "${#SERVERS[@]}" -eq 9 ]]

  for name in wazuh thehive cortex misp zeek suricata mitre; do
    IFS='|' read -r repo ref port env_keys entry_point <<< "${SERVERS[$name]}"
    [[ "${repo}" == "https://github.com/lidless-labs/${name}-mcp.git" ]]
    [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]
  done

  for name in rapid7 sophos; do
    IFS='|' read -r repo ref port env_keys entry_point <<< "${SERVERS[$name]}"
    [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]
  done
}

@test "every MCP row has the start entry point from its pinned package metadata" {
  local inventory name repo ref port env_keys entry_point extra
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh")"
  eval "${inventory}"
  [[ "${#SERVERS[@]}" -eq 9 ]]
  for name in "${!SERVERS[@]}"; do
    IFS='|' read -r repo ref port env_keys entry_point extra <<< "${SERVERS[$name]}"
    [[ -n "${entry_point}" && -z "${extra}" ]]
    case "${name}" in
      wazuh|misp) [[ "${entry_point}" == 'dist/mcp-bin.js' ]] ;;
      mitre) [[ "${entry_point}" == 'dist/cli.js mcp' ]] ;;
      *) [[ "${entry_point}" == 'dist/index.js' ]] ;;
    esac
  done
}

@test "MCP unit template renders each row's entry point including arguments" {
  local inventory name repo ref port env_keys entry_point template unit dest env_file
  local SOC_MCP_BIND_HOST=127.0.0.1
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh")"
  eval "${inventory}"
  template="$(sed -n '/^  cat > "${unit}" <<UEOF$/,/^UEOF$/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${template}" ]]
  for name in "${!SERVERS[@]}"; do
    IFS='|' read -r repo ref port env_keys entry_point <<< "${SERVERS[$name]}"
    unit="${BATS_TEST_TMPDIR}/${name}.service"
    dest="${BATS_TEST_TMPDIR}/${name}-mcp"
    env_file="${BATS_TEST_TMPDIR}/${name}.env"
    eval "${template}"
    run cat "${unit}"
    [[ "${status}" -eq 0 ]]
    [[ "${output}" == *"ExecStart=/usr/local/bin/mcp-proxy --port \${PORT} --host 127.0.0.1 -- /usr/bin/node ${entry_point}"* ]]
  done
}

@test "Node install guard handles missing, old, supported, and newer versions" {
  local script guard version decision all_active dependency_guard
  NODE_MAJOR_VERSION=22
  command() {
    if [[ "$*" == '-v node' ]]; then
      [[ "${version}" != missing ]]
    else
      builtin command "$@"
    fi
  }
  node() { printf '%s\n' "${version}"; }

  for script in \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh"; do
    guard="$(sed -n '/^nodejs_needs_install() {$/,/^}$/p' "${script}")"
    [[ -n "${guard}" ]]
    eval "${guard}"
    for version in missing v20.19.0 v22.0.0 v24.0.0; do
      if nodejs_needs_install; then decision=install; else decision=skip; fi
      case "${version}" in
        missing|v20*) [[ "${decision}" == install ]] ;;
        v22*|v24*) [[ "${decision}" == skip ]] ;;
      esac
    done
  done

  script="${REPO_ROOT}/scripts/components/mcp/deploy.sh"
  guard="$(sed -n '/^nodejs_needs_install() {$/,/^}$/p' "${script}")"
  dependency_guard="$(sed -n 's/^if \(.*all_active.*\); then$/\1/p' "${script}")"
  [[ -n "${dependency_guard}" ]]
  eval "${guard}"
  for all_active in 0 1; do
    for version in missing v20.19.0 v22.0.0 v24.0.0; do
      if eval "${dependency_guard}"; then decision=install; else decision=skip; fi
      if [[ "${all_active}" == 0 || "${version}" == missing || "${version}" == v20* ]]; then
        [[ "${decision}" == install ]]
      else
        [[ "${decision}" == skip ]]
      fi
    done
  done
}

@test "NodeSource cleanup retains healthy repository and keyring but removes stale files on upgrade" {
  local script cleanup version root
  local NODE_MAJOR_VERSION=22
  command() {
    if [[ "$*" == '-v node' ]]; then
      [[ "${version}" != missing ]]
    else
      builtin command "$@"
    fi
  }
  node() { printf '%s\n' "${version}"; }

  for script in \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh"; do
    cleanup="$(sed -n '/^cleanup_nodesource_config() {$/,/^}$/p' "${script}")"
    [[ -n "${cleanup}" ]]
    guard="$(sed -n '/^nodejs_needs_install() {$/,/^}$/p' "${script}")"
    [[ -n "${guard}" ]]
    eval "${guard}"
    eval "${cleanup}"
    root="${BATS_TEST_TMPDIR}/cleanup-${script##*/}-$(basename "$(dirname "${script}")")"
    mkdir -p "${root}/etc/apt/sources.list.d" "${root}/etc/apt/keyrings" "${root}/usr/share/keyrings"
    touch "${root}/etc/apt/sources.list.d/nodesource.list" \
      "${root}/etc/apt/sources.list.d/nodesource.sources" \
      "${root}/etc/apt/keyrings/nodesource.gpg" \
      "${root}/usr/share/keyrings/nodesource.gpg"

    version=v22.0.0
    cleanup_nodesource_config "${root}"
    [[ ! -e "${root}/etc/apt/sources.list.d/nodesource.list" ]]
    [[ ! -e "${root}/usr/share/keyrings/nodesource.gpg" ]]
    [[ -e "${root}/etc/apt/sources.list.d/nodesource.sources" ]]
    [[ -e "${root}/etc/apt/keyrings/nodesource.gpg" ]]

    version=v20.19.0
    cleanup_nodesource_config "${root}"
    [[ ! -e "${root}/etc/apt/sources.list.d/nodesource.sources" ]]
    [[ ! -e "${root}/etc/apt/keyrings/nodesource.gpg" ]]
  done
}

@test "NodeSource installer writes a dearmored signed source and installs nodejs" {
  umask 0002
  local script installer root keyring_dir sources_dir sources calls
  local NODE_MAJOR_VERSION=22
  curl() {
    [[ "$*" == '-fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key' ]]
    printf 'fixture signing key\n'
  }
  gpg() {
    [[ "$1 $2 $3" == '--dearmor --yes -o' ]]
    cat > "$4"
  }
  dpkg() { [[ "$1" == '--print-architecture' ]] && printf 'amd64\n'; }
  calls="${BATS_TEST_TMPDIR}/apt-calls"
  apt-get() { printf '%s\n' "$*" >> "${calls}"; }

  for script in \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh"; do
    installer="$(sed -n '/^install_nodejs_from_nodesource() {$/,/^}$/p' "${script}")"
    [[ -n "${installer}" ]]
    eval "${installer}"
    root="${BATS_TEST_TMPDIR}/installroot-${script##*/}-$(basename "$(dirname "${script}")")"
    : > "${calls}"
    install_nodejs_from_nodesource "${root}"
    keyring_dir="${root}/etc/apt/keyrings"
    sources_dir="${root}/etc/apt/sources.list.d"
    sources="${sources_dir}/nodesource.sources"
    [[ -f "${keyring_dir}/nodesource.gpg" ]]
    [[ "$(stat -c '%a' "${keyring_dir}/nodesource.gpg")" == 644 ]]
    [[ "$(cat "${keyring_dir}/nodesource.gpg")" == 'fixture signing key' ]]
    grep -Fxq 'Types: deb' "${sources}"
    grep -Fxq 'URIs: https://deb.nodesource.com/node_22.x' "${sources}"
    grep -Fxq 'Suites: nodistro' "${sources}"
    grep -Fxq 'Components: main' "${sources}"
    grep -Fxq 'Architectures: amd64' "${sources}"
    grep -Fxq "Signed-By: ${keyring_dir}/nodesource.gpg" "${sources}"
    grep -Fxq 'update -qq' "${calls}"
    grep -Fxq 'install -y -qq nodejs' "${calls}"
  done
}

@test "orchestrator forwards NODE_MAJOR_VERSION to component deploy" {
  local deploy_block calls
  local NODE_MAJOR_VERSION=22 SOC_STATE_DIR=/tmp/state SOC_COMPONENT=mcp SOC_PRESET=standard
  local OPT_MCP_BIND_HOST="127.0.0.$((2 - 1))" vmid=999 remote_deploy=/tmp/mcp-deploy.sh
  calls="${BATS_TEST_TMPDIR}/deploy-env"
  deploy_block="$(sed -n '/^  if ! pct exec "${vmid}" -- env \\/,/^  fi$/p' "${REPO_ROOT}/scripts/install.sh")"
  [[ -n "${deploy_block}" ]]
  pct() { printf '%s\n' "$*" >> "${calls}"; }
  eval "${deploy_block}"
  grep -Fq 'NODE_MAJOR_VERSION=22' "${calls}"
}

@test "Node deploy scripts use the shared major and signed NodeSource repository" {
  local script
  for script in \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh"; do
    [[ "$(grep -c 'NODE_MAJOR_VERSION' "${script}")" -gt 0 ]]
    if grep -Eq 'Node(\.js)?[[:space:]]+(20|22)|nodesource\.com/node_(20|22)\.x|setup_(20|22)\.x' "${script}"; then
      return 1
    fi
    if grep -Fq '| bash' "${script}"; then
      return 1
    fi
    grep -Fq 'https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key' "${script}"
    grep -Fq 'Signed-By: ${keyring_dir}/nodesource.gpg' "${script}"
    grep -Fq 'nodesource.list' "${script}"
    grep -Fq 'nodesource.sources' "${script}"
    grep -Fq '/usr/share/keyrings/nodesource.gpg' "${script}"
  done
  [[ "$(grep -c '^NODE_MAJOR_VERSION=22$' "${REPO_ROOT}/scripts/lib/nodejs.sh")" -eq 1 ]]
  grep -Fq 'NODE_MAJOR_VERSION' "${REPO_ROOT}/docs/adding-a-component.md"
}

@test "MCP existing clone resets origin to its pinned repository before fetch" {
  local clone_update dest repo
  dest="${BATS_TEST_TMPDIR}/existing-mcp"
  repo='https://github.com/lidless-labs/wazuh-mcp.git'
  mkdir -p "${dest}/.git"
  clone_update="$(sed -n '/^  if \[\[ -d "${dest}\/.git" \]\]; then$/,/^  else$/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${clone_update}" ]]
  clone_update="${clone_update%  else}fi"
  git() { printf '%s\n' "$*"; }
  run eval "${clone_update}"
  [[ "${status}" -eq 0 ]]
  [[ "${lines[0]}" == "-C ${dest} remote set-url origin ${repo}" ]]
  [[ "${lines[1]}" == "-C ${dest} fetch --quiet origin" ]]
  [[ "${#lines[@]}" -eq 2 ]]
}

@test "shared MCP selection defaults to seven and requires explicit opt-in" {
  source "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh"
  mcp_select_servers
  [[ "${MCP_SERVERS[*]}" == 'wazuh thehive cortex misp zeek suricata mitre' ]]
  mcp_select_servers 1
  [[ "${MCP_SERVERS[*]}" == 'wazuh thehive cortex misp zeek suricata mitre rapid7 sophos' ]]
  run mcp_select_servers true
  assert_failure 2
  assert_output 'SOC_MCP_EXTRA_SERVERS must be 0 or 1'
}

# Execute the actual component entry points with all host paths redirected to
# a temporary tree and every service/network command replaced by a harmless stub.
make_mcp_fixture() {
  export MCP_FIXTURE="${BATS_TEST_TMPDIR}/fixture"
  export MCP_CALLS="${MCP_FIXTURE}/calls"
  export NODE_MAJOR_VERSION=22
  mkdir -p "${MCP_FIXTURE}/bin" "${MCP_FIXTURE}/scripts" "${MCP_FIXTURE}/units" "${MCP_FIXTURE}/credentials"
  local script
  for script in deploy.sh verify.sh integrate.sh servers.lib.sh; do
    sed -e 's|\${BASH_SOURCE\[0\]%/\*}/../../lib/json-out.sh|${REPO_ROOT}/scripts/lib/json-out.sh|' \
        -e "s|/opt/soc-mcp|${MCP_FIXTURE}/install|g" \
        -e "s|/etc/apt|${MCP_FIXTURE}/apt|g" \
        -e "s|/usr/share/keyrings|${MCP_FIXTURE}/usr/share/keyrings|g" \
        -e "s|/etc/soc-mcp|${MCP_FIXTURE}/env|g" \
        -e "s|/etc/systemd/system|${MCP_FIXTURE}/units|g" \
        -e "s|/etc/soc-stack|${MCP_FIXTURE}/credentials|g" \
        -e "s|/usr/local/bin/mcp-proxy|${MCP_FIXTURE}/bin/mcp-proxy|g" \
        "${REPO_ROOT}/scripts/components/mcp/${script}" > "${MCP_FIXTURE}/scripts/${script}"
  done
  cat > "${MCP_FIXTURE}/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -eu
cmd="${0##*/}"
printf '%s %s\n' "${cmd}" "$*" >> "${MCP_CALLS}"
case "${cmd}" in
  systemctl)
    action="$1"; unit="${*: -1}"; unit="${unit%.service}"
    case "${action}" in
      enable) touch "${MCP_FIXTURE}/units/${unit}.enabled" ;;
      restart) touch "${MCP_FIXTURE}/units/${unit}.active" ;;
      is-enabled) [[ -f "${MCP_FIXTURE}/units/${unit}.enabled" ]] ;;
      is-active) [[ -f "${MCP_FIXTURE}/units/${unit}.active" ]] ;;
      disable) rm -f "${MCP_FIXTURE}/units/${unit}.enabled" "${MCP_FIXTURE}/units/${unit}.active" ;;
    esac ;;
  npm) ;;
  git) if [[ "$1" == clone ]]; then mkdir -p "${@: -1}/.git"; fi ;;
  hostname) echo 192.0.2.1 ;;
  mcp-proxy) echo "mcp-proxy 0.15.0" ;;
  node) echo v22.0.0 ;;
  openssl) echo fixture-token ;;
  pct)
    action="$1"; shift 2
    case "${action}" in
      push) cp "$1" "$2" ;;
      exec) shift; "$@" ;;
      *) exit 99 ;;
    esac ;;
  *) exit 99 ;;
esac
STUB
  chmod +x "${MCP_FIXTURE}/bin/stub"
  for script in systemctl npm git hostname node openssl pct curl apt-get mcp-proxy; do
    ln -s stub "${MCP_FIXTURE}/bin/${script}"
  done
  export PATH="${MCP_FIXTURE}/bin:${PATH}"
}

@test "component entry points agree on default and opt-in deployments in a harmless fixture" {
  make_mcp_fixture
  local opt expected name port
  for opt in 0 1; do
    expected=$((7 + 2 * opt))
    export SOC_STATE_DIR="${MCP_FIXTURE}/state-${opt}"
    # Model an already active default set so dependency installation is skipped.
    for name in wazuh thehive cortex misp zeek suricata mitre; do
      touch "${MCP_FIXTURE}/units/soc-mcp-${name}.active"
    done
    if [[ "${opt}" == 1 ]]; then
      touch "${MCP_FIXTURE}/units/soc-mcp-rapid7.active" "${MCP_FIXTURE}/units/soc-mcp-sophos.active"
    fi
    : > "${MCP_CALLS}"
    run env SOC_MCP_EXTRA_SERVERS="${opt}" bash "${MCP_FIXTURE}/scripts/deploy.sh"
    assert_success
    assert_output --partial "deployed ${expected} MCP servers"
    if [[ "${opt}" == 0 ]]; then
      assert_output --partial 'skipping rapid7 and sophos (archived upstream)'
      [[ ! -e "${MCP_FIXTURE}/env/rapid7.env" ]]
      [[ ! -e "${MCP_FIXTURE}/env/sophos.env" ]]
    else
      assert_output --partial 'WARNING: rapid7 and sophos upstream repositories are archived'
    fi
    [[ "$(jq '.mcp_endpoints | length' "${SOC_STATE_DIR}/state/mcp.json")" == "${expected}" ]]
    port=3001
    while IFS= read -r name; do
      [[ "${name}" == "http://127.0.0.1:${port}/sse" ]]
      port=$((port + 1))
    done < <(jq -r '.mcp_endpoints[].url' "${SOC_STATE_DIR}/state/mcp.json")
    [[ "$(grep -c '^git .*checkout' "${MCP_CALLS}")" == "${expected}" ]]
    [[ "$(grep -c '^systemctl enable' "${MCP_CALLS}")" == "${expected}" ]]

    # Verification uses deployed state even when the operator flag disagrees.
    : > "${MCP_CALLS}"
    run env SOC_STATE_DIR="${MCP_FIXTURE}/unused" SOC_MCP_EXTRA_SERVERS="$((1 - opt))" bash "${MCP_FIXTURE}/scripts/verify.sh" "${SOC_STATE_DIR}"
    assert_success
    [[ "$(grep -c '^systemctl is-enabled' "${MCP_CALLS}")" == "${expected}" ]]

    jq '.lxc.vmid = 9999' "${SOC_STATE_DIR}/state/mcp.json" > "${SOC_STATE_DIR}/state/new.json"
    mv "${SOC_STATE_DIR}/state/new.json" "${SOC_STATE_DIR}/state/mcp.json"
    printf 'RAPID7_URL=https://example.invalid\nRAPID7_API_KEY=fixture\n' > "${MCP_FIXTURE}/credentials/rapid7.env"
    printf 'SOPHOS_CLIENT_ID=fixture\nSOPHOS_CLIENT_SECRET=fixture\n' > "${MCP_FIXTURE}/credentials/sophos.env"
    : > "${MCP_CALLS}"
    run env SOC_MCP_EXTRA_SERVERS="$((1 - opt))" bash "${MCP_FIXTURE}/scripts/integrate.sh"
    assert_success
    if [[ "${opt}" == 0 ]]; then
      [[ "$(grep -c '^systemctl restart' "${MCP_CALLS}")" == 1 ]]
      [[ "$(cat "${MCP_CALLS}")" != *rapid7* ]]
      [[ "$(cat "${MCP_CALLS}")" != *sophos* ]]
    else
      [[ "$(grep -c '^systemctl restart' "${MCP_CALLS}")" == 3 ]]
      assert_output --partial 'wired rapid7-mcp'
      assert_output --partial 'wired sophos-mcp'
    fi
  done
}

@test "opting out after nine deployed stops and disables only archived units" {
  make_mcp_fixture
  export SOC_STATE_DIR="${MCP_FIXTURE}/state"
  local name
  for name in wazuh thehive cortex misp zeek suricata mitre rapid7 sophos; do
    touch "${MCP_FIXTURE}/units/soc-mcp-${name}.active"
  done
  run env SOC_MCP_EXTRA_SERVERS=1 bash "${MCP_FIXTURE}/scripts/deploy.sh"
  assert_success
  [[ "$(jq '.mcp_endpoints | length' "${SOC_STATE_DIR}/state/mcp.json")" == 9 ]]
  # Also cover an active unit whose boot enablement was already removed.
  rm "${MCP_FIXTURE}/units/soc-mcp-sophos.enabled"
  touch "${MCP_FIXTURE}/units/unrelated.active"
  : > "${MCP_CALLS}"
  run env SOC_MCP_EXTRA_SERVERS=0 bash "${MCP_FIXTURE}/scripts/deploy.sh"
  assert_success
  for name in rapid7 sophos; do
    assert_output --partial "stopping and disabling unselected soc-mcp-${name}.service"
    [[ ! -e "${MCP_FIXTURE}/units/soc-mcp-${name}.enabled" ]]
    [[ ! -e "${MCP_FIXTURE}/units/soc-mcp-${name}.active" ]]
  done
  [[ "$(grep -c '^systemctl disable --now' "${MCP_CALLS}")" == 2 ]]
  [[ -f "${MCP_FIXTURE}/units/unrelated.active" ]]
  [[ "$(jq '.mcp_endpoints | length' "${SOC_STATE_DIR}/state/mcp.json")" == 7 ]]
  : > "${MCP_CALLS}"
  run env SOC_MCP_EXTRA_SERVERS=0 bash "${MCP_FIXTURE}/scripts/deploy.sh"
  assert_success
  [[ "$(cat "${MCP_CALLS}")" != *'systemctl disable'* ]]
}

@test "MCP verify fails visibly without deployed state and checks no units" {
  make_mcp_fixture
  : > "${MCP_CALLS}"
  run bash "${MCP_FIXTURE}/scripts/verify.sh" "${MCP_FIXTURE}/missing"
  assert_failure 2
  assert_output --partial 'MCP state file missing:'
  [[ ! -s "${MCP_CALLS}" ]]
}

@test "integration assertion probes exactly the seven or nine recorded endpoint URLs" {
  local count result
  export MCP_HTTP_CALLS="${BATS_TEST_TMPDIR}/http-calls"
  mkdir -p "${BATS_TEST_TMPDIR}/http-bin"
  cat > "${BATS_TEST_TMPDIR}/http-bin/curl" <<'STUB'
#!/usr/bin/env bash
while (( $# )); do
  if [[ "$1" == --header && "${2:-}" == @- ]]; then
    IFS= read -r header
    if [[ "${header}" == "Authorization: Bearer fixture" ]]; then
      printf '%s\n' "${*: -1}" >> "${MCP_HTTP_CALLS}"
      printf 200
      exit 0
    fi
    break
  fi
  shift
done
printf 401
STUB
  chmod +x "${BATS_TEST_TMPDIR}/http-bin/curl"
  for count in 7 9; do
    result="${BATS_TEST_TMPDIR}/result-${count}.json"
    # Deliberately use non-default addresses/ports to detect reconstructed URLs.
    jq -n --argjson count "${count}" '{components:[{name:"mcp",status:"deployed",
      mcp_endpoints:[range(0;$count) | {name:("fixture-"+tostring),
      url:("http://192.0.2.2:"+((4100+.)|tostring)+"/sse"),token:"fixture"}]}]}' > "${result}"
    : > "${MCP_HTTP_CALLS}"
    run env PATH="${BATS_TEST_TMPDIR}/http-bin:${PATH}" bash "${REPO_ROOT}/tests/integration/assert-mcp.sh" "${result}"
    assert_success
    assert_output --partial "all ${count} MCP SSE endpoints enforce their bearer token"
    diff <(jq -r '.components[0].mcp_endpoints[].url' "${result}") "${MCP_HTTP_CALLS}"
  done
  printf '{"components":[{"name":"mcp","status":"deployed","mcp_endpoints":[]}]}' > "${result}"
  run bash "${REPO_ROOT}/tests/integration/assert-mcp.sh" "${result}"
  assert_failure
  assert_output --partial 'missing or empty mcp_endpoints'
}

@test "MCP env files set the bearer variable mcp-proxy reads, on new and existing files" {
  local block name port env_keys token env_file
  block="$(sed -n '/^  env_file="\/etc\/soc-mcp\/${name}.env"$/,/^  mv "${env_tmp}" "${env_file}"$/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${block}" ]]
  block="${block//\/etc\/soc-mcp/${BATS_TEST_TMPDIR}/soc-mcp}"
  name=wazuh port=3001 env_keys="WAZUH_URL,WAZUH_USER"

  # Fresh install writes the variable once.
  token=aa11
  eval "${block}"
  env_file="${BATS_TEST_TMPDIR}/soc-mcp/wazuh.env"
  [[ "$(grep -c '^MCP_PROXY_AUTH_TOKEN=aa11$' "${env_file}")" -eq 1 ]]

  # An earlier deploy wrote only MCP_BEARER_TOKEN plus integrated credentials.
  printf 'PORT=3001\nMCP_BEARER_TOKEN=bb22\nWAZUH_URL=https://wazuh.example.invalid\n' > "${env_file}"
  token=bb22
  eval "${block}"
  [[ "$(grep -c '^MCP_PROXY_AUTH_TOKEN=' "${env_file}")" -eq 1 ]]
  grep -q '^MCP_PROXY_AUTH_TOKEN=bb22$' "${env_file}"
  grep -q '^WAZUH_URL=https://wazuh.example.invalid$' "${env_file}"

  # A stale value is replaced, not duplicated.
  token=cc33
  eval "${block}"
  [[ "$(grep -c '^MCP_PROXY_AUTH_TOKEN=' "${env_file}")" -eq 1 ]]
  grep -q '^MCP_PROXY_AUTH_TOKEN=cc33$' "${env_file}"
  [[ "$(stat -c '%a' "${env_file}")" == 600 ]]
}

@test "provider integration reads only literal KEY=VALUE data for each selected server" {
  make_mcp_fixture
  mkdir -p "${MCP_FIXTURE}/env"
  cat > "${SOC_STATE_DIR}/state/mcp.json" <<'EOF_STATE'
{"status":"deployed","lxc":{"vmid":9999},"mcp_endpoints":[{"name":"rapid7"},{"name":"sophos"}]}
EOF_STATE
  cat > "${MCP_FIXTURE}/credentials/rapid7.env" <<'EOF_RAPID7'
# comment
RAPID7_URL='https://192.0.2.1'
 RAPID7_URL=https://198.51.100.1
RAPID7_API_KEY="fixture-${PROVIDER_SUFFIX}=key"
SOPHOS_CLIENT_SECRET=wrong-provider
EOF_RAPID7
  printf '%s\n' "SOPHOS_CLIENT_ID='fixture-id'" "SOPHOS_CLIENT_SECRET='literal-fixture'" \
    > "${MCP_FIXTURE}/credentials/sophos.env"

  run env PROVIDER_SUFFIX=expanded SOPHOS_CLIENT_SECRET=ambient bash "${MCP_FIXTURE}/scripts/integrate.sh"
  assert_success
  cat > "${MCP_FIXTURE}/expected-rapid7.env" <<'EOF_EXPECTED'
RAPID7_URL="https://192.0.2.1"
RAPID7_API_KEY="fixture-\${PROVIDER_SUFFIX}=key"
EOF_EXPECTED
  cmp "${MCP_FIXTURE}/expected-rapid7.env" "${MCP_FIXTURE}/env/rapid7.env"
  [[ "$(cat "${MCP_FIXTURE}/env/sophos.env")" == $'SOPHOS_CLIENT_ID="fixture-id"\nSOPHOS_CLIENT_SECRET="literal-fixture"' ]]
}

@test "provider env wiring preserves literal special characters with LF and CRLF" {
  make_mcp_fixture
  mkdir -p "${MCP_FIXTURE}/env"
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":9999},"mcp_endpoints":[{"name":"rapid7"}]}' \
    > "${SOC_STATE_DIR}/state/mcp.json"

  cat > "${MCP_FIXTURE}/credentials/rapid7.env" <<'EOF_RAPID7'
RAPID7_URL=https://192.0.2.1
RAPID7_API_KEY=' fixture\path=$literal "quoted" $( ) ` ` '
EOF_RAPID7
  run bash "${MCP_FIXTURE}/scripts/integrate.sh"
  assert_success
  cp "${MCP_FIXTURE}/env/rapid7.env" "${MCP_FIXTURE}/lf.env"

  sed 's/$/\r/' "${MCP_FIXTURE}/credentials/rapid7.env" > "${MCP_FIXTURE}/crlf.env"
  mv "${MCP_FIXTURE}/crlf.env" "${MCP_FIXTURE}/credentials/rapid7.env"
  run bash "${MCP_FIXTURE}/scripts/integrate.sh"
  assert_success
  cmp "${MCP_FIXTURE}/lf.env" "${MCP_FIXTURE}/env/rapid7.env"

  cat > "${MCP_FIXTURE}/expected.env" <<'EOF_EXPECTED'
RAPID7_URL="https://192.0.2.1"
RAPID7_API_KEY=" fixture\\path=\$literal \"quoted\" \$( ) \` \` "
EOF_EXPECTED
  cmp "${MCP_FIXTURE}/expected.env" "${MCP_FIXTURE}/env/rapid7.env"
}

@test "provider env files never execute command substitution or backticks" {
  make_mcp_fixture
  mkdir -p "${MCP_FIXTURE}/env"
  printf '%s\n' '{"status":"deployed","lxc":{"vmid":9999},"mcp_endpoints":[{"name":"rapid7"}]}' \
    > "${SOC_STATE_DIR}/state/mcp.json"
  local marker="${MCP_FIXTURE}/executed"
  {
    printf 'RAPID7_URL=https://192.0.2.1\n'
    printf 'RAPID7_API_KEY=$(touch %s)`touch %s`\n' "${marker}" "${marker}"
    printf '$(touch %s)\n' "${marker}"
    printf 'UNUSED_KEY=`touch %s`\n' "${marker}"
  } > "${MCP_FIXTURE}/credentials/rapid7.env"

  run bash "${MCP_FIXTURE}/scripts/integrate.sh"
  [[ ! -e "${marker}" ]]
  ! grep -q '^UNUSED_KEY=' "${MCP_FIXTURE}/env/rapid7.env"
}

# Exercise installer exit status with the real MCP script and isolated provider files.
run_provider_install() {
  export SOC_TEST_MODE=1
  source "${REPO_ROOT}/scripts/install.sh"
  parse_args --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}"
  source_libs
  source_libs() { :; }
  check_root() { :; }
  check_proxmox_version() { :; }
  bootstrap_deps() { :; }
  check_deps() { :; }
  check_bridge() { :; }
  check_storage() { :; }
  check_static_address_conflicts() { :; }
  deploy_one() { :; }
  lxc_has_tag() { [[ "$1 $2" == '9999 soc-stack-fixture' ]]; }

  COMPONENTS_DIR="${MCP_FIXTURE}/components"
  mkdir -p "${COMPONENTS_DIR}/mcp"
  printf '#!/usr/bin/env bash\nexec bash %q\n' "${MCP_FIXTURE}/scripts/integrate.sh" \
    > "${COMPONENTS_DIR}/mcp/integrate.sh"
  chmod +x "${COMPONENTS_DIR}/mcp/integrate.sh"
  run main --non-interactive --components mcp --storage local \
    --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}" \
    --json-out "${BATS_TEST_TMPDIR}/result.json" --mcp-config-out "${BATS_TEST_TMPDIR}/mcp.json" \
    --navigator-out "${BATS_TEST_TMPDIR}/navigator.json"
}

prepare_provider_integration() {
  local provider="$1"
  make_mcp_fixture
  mkdir -p "${MCP_FIXTURE}/env"
  jq -n --arg name "${provider}" '{
    status:"deployed", lxc:{vmid:9999,owner_tag:"soc-stack-fixture"},
    mcp_endpoints:[{$name,url:"https://192.0.2.1",token:"fixture"}]
  }' > "${SOC_STATE_DIR}/state/mcp.json"
}

assert_provider_degraded() {
  local provider="$1" missing="$2"
  assert_failure 4
  jq -e --arg name "${provider}-mcp" --arg reason "Missing required provider settings (${missing})" '
    any(.errors[]; .phase == "integration" and .name == $name and .status == "degraded" and .reason == $reason)
  ' "${BATS_TEST_TMPDIR}/result.json"
  [[ ! -e "${MCP_FIXTURE}/env/${provider}.env" && ! -e "${MCP_CALLS}" ]]
}

@test "Rapid7 reports a missing API key without writing or restarting" {
  prepare_provider_integration rapid7
  printf '%s\n' 'RAPID7_URL=https://192.0.2.1' > "${MCP_FIXTURE}/credentials/rapid7.env"
  export RAPID7_API_KEY=ambient

  run_provider_install
  assert_provider_degraded rapid7 RAPID7_API_KEY
}

@test "Sophos reports blank and absent required credentials without writing or restarting" {
  prepare_provider_integration sophos
  printf '%s\n' 'SOPHOS_CLIENT_ID=fixture' 'SOPHOS_CLIENT_SECRET=" "' \
    > "${MCP_FIXTURE}/credentials/sophos.env"

  run_provider_install
  assert_provider_degraded sophos SOPHOS_CLIENT_SECRET

  rm "${MCP_FIXTURE}/credentials/sophos.env"
  run_provider_install
  assert_provider_degraded sophos 'SOPHOS_CLIENT_ID SOPHOS_CLIENT_SECRET'
}
