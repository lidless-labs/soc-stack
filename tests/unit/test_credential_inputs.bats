#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/state-root"
  export SOC_SECRETS_DIR="${SOC_STATE_DIR}/secrets"
  export FIXTURE="${BATS_TEST_TMPDIR}/fixture"
  SPECIAL_CREDENTIAL=$'fixture-"double"-\'single\'-\\backslash\nsecond-line'
  export TMPDIR="${FIXTURE}/tmp"
  mkdir -p "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}" "${FIXTURE}/bin" "${TMPDIR}"
  chmod 700 "${SOC_SECRETS_DIR}"
  export REAL_JQ
  REAL_JQ="$(command -v jq)"
  export PATH="${FIXTURE}/bin:${PATH}"
  cat > "${FIXTURE}/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
name="${0##*/}"
printf '%s\0' "${name}" "$@" >> "${FIXTURE}/argv"
case "${name}" in
  jq) exec "${REAL_JQ}" "$@" ;;
  pct) exit 99 ;;
  apt-get|npm) ;;
  dpkg) echo amd64 ;;
  hostname) echo 192.0.2.1 ;;
  gpg) cat > "${*: -1}" ;;
  openssl) echo fixture-generated ;;
  node) echo v22.0.0 ;;
  git)
    if [[ "$1" == clone ]]; then mkdir -p "${*: -1}/.git"; fi ;;
  systemctl)
    case "$1:$*" in
      *rapid7*|*sophos*) exit 1 ;;
      *) ;;
    esac ;;
  docker)
    case "$4" in
      ps) if [[ -e "${FIXTURE}/running" ]]; then echo 'misp-core running'; fi ;;
      up) ;;
      exec) [[ "$5:$6" == '-T:misp-core' ]]; echo "${FIXTURE_MISP_KEY}" ;;
      *) exit 99 ;;
    esac ;;
  curl)
    url= body= auth= method=GET
    while (( $# )); do
      case "$1" in
        -H|--header)
          case "$2" in
            @-) auth="$(cat)" ;;
            @*)
              header_file="${2#@}"
              [[ "$(stat -c '%a' "${header_file}")" == 600 ]]
              header_dir="${header_file%/*}"
              printf '%s\t%s\n' "$(stat -c '%a' "${header_dir}")" "${header_dir}" >> "${FIXTURE}/header-dirs"
              auth="$(cat "${header_file}")" ;;
            Authorization:*) auth="$2" ;;
          esac
          shift ;;
        -d|--data)
          body="$2"
          if [[ "${body}" == @- ]]; then body="$(cat)"; fi
          shift ;;
        -X) method="$2"; shift ;;
        http*) url="$1" ;;
      esac
      shift
    done
    case "${url}" in
      */api/v1/config/cortex)
        printf '%s' "${auth}" > "${FIXTURE}/th-${method}-header"
        if [[ "${method}" == PUT ]]; then
          printf '%s' "${body}" > "${FIXTURE}/th-body"
          if [[ -e "${FIXTURE}/reject-request" ]]; then exit 22; fi
        else
          printf '%s' '{"servers":[]}'
        fi ;;
      */users/edit/1)
        printf '%s' "${auth}" > "${FIXTURE}/misp-post-header"
        printf '%s' "${body}" > "${FIXTURE}/misp-body" ;;
      */users/view/me)
        printf '%s' "${auth}" > "${FIXTURE}/misp-get-header"
        if [[ -e "${FIXTURE}/reject-request" ]]; then exit 22; fi ;;
      */users/heartbeat|*/gpg) ;;
      *) exit 99 ;;
    esac ;;
  *) exit 99 ;;
esac
STUB
  chmod +x "${FIXTURE}/bin/stub"
  local command
  for command in jq curl pct apt-get npm dpkg hostname gpg openssl node git systemctl docker; do
    ln -s stub "${FIXTURE}/bin/${command}"
  done
}

assert_fixture_off_argv() {
  local value encoded arg
  local -a args
  mapfile -d '' -t args < "${FIXTURE}/argv"
  for value in "$@"; do
    encoded="$("${REAL_JQ}" -cn --arg value "${value}" '$value')"
    encoded="${encoded:1:-1}"
    for arg in "${args[@]}"; do
      if [[ "${arg}" == *"${value}"* || "${arg}" == *"${encoded}"* ]]; then
        echo 'Fixture credential found in recorded arguments' >&2
        return 1
      fi
    done
  done
}

assert_header_cleanup() {
  local -a directories
  mapfile -t directories < "${FIXTURE}/header-dirs"
  assert_equal "${#directories[@]}" 2
  assert_equal "${directories[0]}" "${directories[1]}"
  local mode dir
  IFS=$'\t' read -r mode dir <<< "${directories[0]}"
  assert_equal "${mode}" 700
  assert_equal "${dir%/*}" "${TMPDIR}"
  [[ ! -e "${dir}" ]]
}

prepare_thehive() {
  "${REAL_JQ}" -n --arg key "${SPECIAL_CREDENTIAL}" '{
    thehive: {url:"http://192.0.2.1", api_key:"fixture-thehive-key"},
    cortex: {url:"http://192.0.2.2", api_key:$key}
  }' > "${SOC_STATE_DIR}/state/thehive-cortex.json"
}

prepare_misp() {
  mkdir -p "${FIXTURE}/etc/apt/sources.list.d"
  printf 'VERSION_CODENAME=fixture\n' > "${FIXTURE}/etc/os-release"
  sed -e "s|/opt/soc-stack/misp|${FIXTURE}/stack|g" \
      -e "s|/etc/|${FIXTURE}/etc/|g" \
      "${REPO_ROOT}/scripts/components/misp/deploy.sh" > "${FIXTURE}/deploy.sh"
  export FIXTURE_MISP_KEY=fixture0123456789fixture0123456789test42
  printf '%s\n' "${SPECIAL_CREDENTIAL}" > "${SOC_SECRETS_DIR}/misp-admin.txt"
  chmod 600 "${SOC_SECRETS_DIR}/misp-admin.txt"
}

@test "TheHive integration passes credentials through request input" {
  prepare_thehive
  run bash "${REPO_ROOT}/scripts/components/thehive-cortex/integrate.sh"
  assert_success
  [[ "$(cat "${FIXTURE}/th-GET-header")" == 'Authorization: Bearer fixture-thehive-key' ]]
  [[ "$(cat "${FIXTURE}/th-PUT-header")" == 'Authorization: Bearer fixture-thehive-key' ]]
  "${REAL_JQ}" -e --arg key "${SPECIAL_CREDENTIAL}" '.servers == [
    {name:"S3-CORTEX", url:"http://192.0.2.2", auth:{type:"bearer", key:$key}}
  ]' "${FIXTURE}/th-body" >/dev/null
  assert_fixture_off_argv fixture-thehive-key "${SPECIAL_CREDENTIAL}"
  assert_header_cleanup
}

@test "MISP refresh reads persisted credentials for its state" {
  prepare_misp
  printf '%s\n' "${FIXTURE_MISP_KEY}" > "${SOC_SECRETS_DIR}/misp-apikey.txt"
  chmod 600 "${SOC_SECRETS_DIR}/misp-apikey.txt"
  touch "${FIXTURE}/running"
  run bash "${FIXTURE}/deploy.sh"
  assert_success
  "${REAL_JQ}" -e --arg key "${FIXTURE_MISP_KEY}" --arg password "${SPECIAL_CREDENTIAL}" \
    '.status == "deployed" and .api_key == $key and .admin_password == $password' \
    "${SOC_STATE_DIR}/state/misp.json" >/dev/null
  assert_fixture_off_argv "${SPECIAL_CREDENTIAL}" "${FIXTURE_MISP_KEY}"
}

@test "MISP fresh deploy passes credentials through request and state input" {
  prepare_misp
  run bash "${FIXTURE}/deploy.sh"
  assert_success
  [[ "$(cat "${FIXTURE}/misp-post-header")" == "Authorization: ${FIXTURE_MISP_KEY}" ]]
  [[ "$(cat "${FIXTURE}/misp-get-header")" == "Authorization: ${FIXTURE_MISP_KEY}" ]]
  "${REAL_JQ}" -e --arg password "${SPECIAL_CREDENTIAL}" \
    '.password == $password and .confirm_password == $password' \
    "${FIXTURE}/misp-body" >/dev/null
  "${REAL_JQ}" -e --arg key "${FIXTURE_MISP_KEY}" --arg password "${SPECIAL_CREDENTIAL}" \
    '.status == "deployed" and .api_key == $key and .admin_password == $password' \
    "${SOC_STATE_DIR}/state/misp.json" >/dev/null
  assert_fixture_off_argv "${SPECIAL_CREDENTIAL}" "${FIXTURE_MISP_KEY}"
  assert_header_cleanup
}

@test "MCP deploy preserves persisted and generated endpoint tokens in state" {
  mkdir -p "${FIXTURE}/etc/systemd/system"
  cat > "${FIXTURE}/bin/mcp-proxy" <<'PROXY'
#!/usr/bin/env bash
echo 'mcp-proxy 0.15.0'
PROXY
  chmod +x "${FIXTURE}/bin/mcp-proxy"
  cp "${REPO_ROOT}/scripts/components/mcp/servers.lib.sh" "${FIXTURE}/"
  sed -e "s|/opt/soc-mcp|${FIXTURE}/stack|g" \
      -e "s|/etc/|${FIXTURE}/etc/|g" \
      -e "s|/usr/share/keyrings/|${FIXTURE}/keyrings/|g" \
      -e "s|/usr/local/bin/mcp-proxy|${FIXTURE}/bin/mcp-proxy|g" \
      "${REPO_ROOT}/scripts/components/mcp/deploy.sh" > "${FIXTURE}/deploy.sh"
  printf '%s\n' "${SPECIAL_CREDENTIAL}" > "${SOC_SECRETS_DIR}/mcp-wazuh-token.txt"
  chmod 600 "${SOC_SECRETS_DIR}/mcp-wazuh-token.txt"
  run env NODE_MAJOR_VERSION=22 bash "${FIXTURE}/deploy.sh"
  assert_success
  "${REAL_JQ}" -e --arg token "${SPECIAL_CREDENTIAL}" '
    .status == "deployed" and (.mcp_endpoints | length) == 7 and
    (.mcp_endpoints[] | select(.name == "wazuh") | .token == $token) and
    all(.mcp_endpoints[] | select(.name != "wazuh"); .token == "fixture-generated") and
    (.services | length) == 7' "${SOC_STATE_DIR}/state/mcp.json" >/dev/null
  assert_fixture_off_argv "${SPECIAL_CREDENTIAL}" fixture-generated
}

@test "Final JSON preserves explicitly requested credentials through jq input" {
  source_lib logging
  source_lib json-out
  "${REAL_JQ}" -n --arg password "${SPECIAL_CREDENTIAL}" \
    '{status:"deployed", admin_password:$password}' > "${SOC_STATE_DIR}/state/misp.json"
  local out="${BATS_TEST_TMPDIR}/report.json"
  emit_final_json "${out}" 1
  "${REAL_JQ}" -e --arg password "${SPECIAL_CREDENTIAL}" \
    '.components[0].admin_password == $password' "${out}" >/dev/null
  assert_fixture_off_argv "${SPECIAL_CREDENTIAL}"
}

@test "TheHive removes the private header directory after a rejected update" {
  prepare_thehive
  touch "${FIXTURE}/reject-request"
  run bash "${REPO_ROOT}/scripts/components/thehive-cortex/integrate.sh"
  assert_failure 1
  assert_output --partial 'Cortex link config failed'
  assert_header_cleanup
}

@test "MISP removes the private header directory after failed API verification" {
  prepare_misp
  touch "${FIXTURE}/reject-request"
  run bash "${FIXTURE}/deploy.sh"
  assert_failure 1
  assert_output --partial 'MISP API key verification failed after rotation'
  assert_header_cleanup
}
