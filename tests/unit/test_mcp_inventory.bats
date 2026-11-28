#!/usr/bin/env bats

load helpers/load.bash

# Read only the declaration. Sourcing deploy.sh would provision services.
@test "MCP inventory uses canonical URLs and full commit pins" {
  local inventory name repo ref port env_keys entry_point
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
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
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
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
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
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
    [[ "${output}" == *"ExecStart=/usr/local/bin/mcp-proxy --sse-port \${PORT} --sse-host 127.0.0.1 -- /usr/bin/node ${entry_point}"* ]]
  done
}

@test "Node install guard installs missing and Node 20, skips Node 22" {
  local script guard version decision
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
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh" \
    "${REPO_ROOT}/scripts/setup/components/dashboards.sh"; do
    guard="$(sed -n '/^nodejs_needs_install() {$/,/^}$/p' "${script}")"
    [[ -n "${guard}" ]]
    eval "${guard}"
    for version in missing v20.19.0 v22.0.0; do
      if nodejs_needs_install; then decision=install; else decision=skip; fi
      case "${version}" in
        missing|v20*) [[ "${decision}" == install ]] ;;
        v22*) [[ "${decision}" == skip ]] ;;
      esac
    done
  done
}

@test "Node deploy scripts use the shared major and signed NodeSource repository" {
  local script
  for script in \
    "${REPO_ROOT}/scripts/components/mcp/deploy.sh" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh" \
    "${REPO_ROOT}/scripts/setup/components/dashboards.sh"; do
    [[ "$(grep -c 'NODE_MAJOR_VERSION' "${script}")" -gt 0 ]]
    if grep -Eq 'nodesource\.com/node_(20|22)\.x|setup_(20|22)\.x' "${script}"; then
      return 1
    fi
    if grep -Fq '| bash' "${script}"; then
      return 1
    fi
    grep -Fq 'https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key' "${script}"
    grep -Fq 'Signed-By: /etc/apt/keyrings/nodesource.gpg' "${script}"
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
