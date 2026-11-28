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

@test "MCP installs Node 22 for missing and older Node, preserves 22 and newer" {
  local node_setup version dependency_guard all_active
  node_setup="$(sed -n '/^  if ! command -v node /,/^  fi$/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${node_setup}" ]]
  dependency_guard="$(sed -n '/^if \[\[ "${all_active}" -eq 0 \]\]/,+1p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${dependency_guard}" ]]
  # Evaluate only the dependency guard with mocked commands, never deploy.sh.
  command() {
    if [[ "$*" == '-v node' ]]; then [[ "${version}" != missing ]]; else builtin command "$@"; fi
  }
  node() { printf '%s\n' "${version}"; }
  curl() { printf 'setup-url %s\n' "$*" >&2; }
  bash() { cat; }
  apt-get() { printf 'apt-get %s\n' "$*"; }
  log() { :; }
  for version in missing v20.19.0 v21.7.3 v22.0.0 v24.0.0; do
    run eval "${node_setup}"
    [[ "${status}" -eq 0 ]]
    case "${version}" in
      missing|v20*|v21*)
        [[ "${output}" == *'https://deb.nodesource.com/setup_22.x'* ]]
        [[ "${output}" == *'apt-get install -y -qq nodejs'* ]] ;;
      *) [[ -z "${output}" ]] ;;
    esac
    for all_active in 0 1; do
      run eval "${dependency_guard}"$'\n''echo install-deps'$'\nfi'
      [[ "${status}" -eq 0 ]]
      if [[ "${all_active}" -eq 0 || "${version}" == missing || "${version}" == v20* || "${version}" == v21* ]]; then
        [[ "${output}" == install-deps ]]
      else
        [[ -z "${output}" ]]
      fi
    done
  done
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
