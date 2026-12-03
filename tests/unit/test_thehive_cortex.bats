#!/usr/bin/env bats

load helpers/load.bash

@test "TheHive and Cortex deploy send credentials through request input" {
  local fixture="${BATS_TEST_TMPDIR}/fixture"
  mkdir -p "${fixture}/bin" "${fixture}/tmp" "${fixture}/etc/apt/sources.list.d"
  printf 'VERSION_CODENAME=fixture\n' > "${fixture}/etc/os-release"
  sed -e "s|/opt/soc-stack/thehive-cortex|${fixture}/stack|g" \
      -e "s|/etc/|${fixture}/etc/|g" \
      "${REPO_ROOT}/scripts/components/thehive-cortex/deploy.sh" > "${fixture}/deploy.sh"

  export TH_FIXTURE="${fixture}" TMPDIR="${fixture}/tmp" TH_JQ
  TH_JQ="$(command -v jq)"
  cat > "${fixture}/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "${0##*/}" in
  apt-get) ;;
  dpkg) echo amd64 ;;
  gpg) cat > "${*: -1}" ;;
  hostname) echo 192.0.2.1 ;;
  openssl)
    case "${*: -1}" in
      12) echo fixture-cortex-password ;;
      16) echo fixture-salt ;;
      32) echo fixture-generated ;;
      *) exit 99 ;;
    esac ;;
  docker)
    case "$4" in
      ps|up) ;;
      exec) [[ "$5" == -T ]]
            case "$6" in
              cassandra) ;;
              elasticsearch) shift 6; "$@" ;;
              *) exit 99 ;;
            esac ;;
      *) exit 99 ;;
    esac ;;
  curl|jq)
    for arg in "$@"; do
      case "${arg}" in
        *fixture-cortex-password*|*fixture-salt,*|*fixture-csrf*|*fixture-thehive-password*|*fixture-cortex-key*|*fixture-thehive-key*|*'"secret"'*)
          echo "${0##*/}" >> "${TH_FIXTURE}/credential-argv" ;;
      esac
    done
    if [[ "${0##*/}" == jq ]]; then exec "${TH_JQ}" "$@"; fi

    url= body= jar= header=
    while (( $# )); do
      case "$1" in
        -c) jar="$2"; shift ;;
        -d|--data)
          body="$2"; shift
          if [[ "${body}" == @- ]]; then body="$(cat)"; fi ;;
        --header)
          if [[ "$2" == @- ]]; then header="$(cat)"; fi
          shift ;;
        -H) if [[ "$2" == X-CORTEX-XSRF-TOKEN:* ]]; then header="$2"; fi; shift ;;
        http*) url="$1" ;;
      esac
      shift
    done
    case "${url}" in
      */_update/admin*)
        "${TH_JQ}" -e '.doc.password | startswith("fixture-salt,")' <<< "${body}" >/dev/null
        echo cortex-reset >> "${TH_FIXTURE}/requests" ;;
      */api/login)
        "${TH_JQ}" -e '.user == "admin" and .password == "fixture-cortex-password"' <<< "${body}" >/dev/null
        echo cortex-login >> "${TH_FIXTURE}/requests" ;;
      *:9001/)
        printf 'fixture\tFALSE\t/\tFALSE\t0\tCORTEX-XSRF-TOKEN\tfixture-csrf\n' > "${jar}" ;;
      *:9001/api/organization|*:9001/api/user|*/api/user/thehive/key/renew)
        [[ "${header}" == 'X-CORTEX-XSRF-TOKEN: fixture-csrf' ]]
        echo cortex-csrf >> "${TH_FIXTURE}/requests"
        if [[ "${url}" == */key/renew ]]; then echo '"fixture-cortex-key"'; fi ;;
      */api/v1/session)
        echo thehive-login >> "${TH_FIXTURE}/requests"
        if [[ -f "${TH_FIXTURE}/rotated" ]]; then
          expected=fixture-thehive-password
        else
          expected=secret
        fi
        "${TH_JQ}" -e --arg expected "${expected}" '.password == $expected' <<< "${body}" >/dev/null ;;
      */password/change)
        "${TH_JQ}" -e '.currentPassword == "secret" and .password == "fixture-thehive-password"' <<< "${body}" >/dev/null
        touch "${TH_FIXTURE}/rotated"
        echo thehive-rotate >> "${TH_FIXTURE}/requests" ;;
      */key/renew) echo '"fixture-thehive-key"' ;;
      */api/status|*/_doc/admin*|*/gpg) ;;
      *) exit 99 ;;
    esac ;;
  *) exit 99 ;;
esac
STUB
  chmod +x "${fixture}/bin/stub"
  local command
  for command in apt-get dpkg gpg hostname openssl docker curl jq; do
    ln -s stub "${fixture}/bin/${command}"
  done
  printf '%s' fixture-thehive-password > "${SOC_SECRETS_DIR}/thehive-admin.txt"

  run env PATH="${fixture}/bin:${PATH}" bash "${fixture}/deploy.sh"
  assert_success
  [[ ! -e "${fixture}/credential-argv" ]]
  [[ "$(cat "${fixture}/requests")" == $'cortex-reset\ncortex-login\ncortex-csrf\ncortex-csrf\ncortex-csrf\nthehive-login\nthehive-login\nthehive-rotate\nthehive-login\nthehive-login' ]]
  jq -e '.status == "deployed" and .thehive.api_key == "fixture-thehive-key" and .cortex.api_key == "fixture-cortex-key"' \
    "${SOC_STATE_DIR}/state/thehive-cortex.json" >/dev/null
}
