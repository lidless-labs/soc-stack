#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/state-root"
  export NODE_MAJOR_VERSION=22
  export DASH_ROOT="${BATS_TEST_TMPDIR}/guest"
  export DASH_CALLS="${BATS_TEST_TMPDIR}/calls"
  export EXPECTED_VERVET=924779ee369cdc3920dc89674552bf39d0814e2e
  export EXPECTED_HOTWASH=d008c0671798c4ee32f2630e23c2d042b66ea6eb

  local bin="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${bin}" "${DASH_ROOT}"/etc/{systemd/system,nginx/sites-available,nginx/sites-enabled}
  export PATH="${bin}:${PATH}"
  sed -e "s|/opt/s3-dashboards|${DASH_ROOT}/apps|g" -e "s|/etc/|${DASH_ROOT}/etc/|g" \
    -e "s|/usr/share/keyrings/|${DASH_ROOT}/usr/share/keyrings/|g" \
    "${REPO_ROOT}/scripts/components/dashboards/deploy.sh" > "${BATS_TEST_TMPDIR}/deploy.sh"
  cat > "${bin}/mock" <<'MOCK'
#!/usr/bin/env bash
set -eu
name="${0##*/}"
case "${name}" in
  node) echo v22.0.0 ;;
  hostname) echo 192.0.2.10 ;;
  nginx|apt-get) ;;
  systemctl) [[ "${1}" != is-active || "${MOCK_ACTIVE:-0}" == 1 ]] ;;
  curl)
    printf '%s\n' "${*: -1}" >> "${DASH_CALLS}"
    printf 200
    ;;
  npm)
    if [[ "${1}" != -v ]]; then
      printf 'npm %s %s\n' "${PWD#"${DASH_ROOT}/apps/"}" "$*" >> "${DASH_CALLS}"
    fi
    ;;
  npx)
    printf 'npx %s %s\n' "${PWD#"${DASH_ROOT}/apps/"}" "$*" >> "${DASH_CALLS}"
    ;;
  git)
    printf 'git %s\n' "$*" >> "${DASH_CALLS}"
    [[ "${1}" == -C ]] || exit 97
    dir="$2"
    case "$3" in
      init) mkdir -p "${dir}/.git" "${dir}/web/src"
            printf '    <BrowserRouter>\n' > "${dir}/web/src/App.tsx" ;;
      fetch)
        [[ "$4" == --quiet && "$5" == --depth=1 ]]
        case "${dir##*/}:$6:$7" in
          "vervet:https://github.com/lidless-labs/vervet.git:${EXPECTED_VERVET}"|\
          "hotwash:https://github.com/lidless-labs/hotwash.git:${EXPECTED_HOTWASH}") ;;
          *) exit 96 ;;
        esac ;;
      checkout) [[ "$4 $5 $6 $7" == '--quiet --detach --force FETCH_HEAD' ]] ;;
      rev-parse)
        [[ "$4 $5" == '--verify HEAD' ]]
        if [[ "${MOCK_UNREADABLE:-}" == "${dir##*/}" ]]; then exit 95; fi
        if [[ "${MOCK_MISMATCH:-}" == "${dir##*/}" ]]; then
          printf '%040d\n' 1
        elif [[ "${dir##*/}" == vervet ]]; then
          printf '%s\n' "${EXPECTED_VERVET}"
        else
          printf '%s\n' "${EXPECTED_HOTWASH}"
        fi ;;
      *) exit 94 ;;
    esac ;;
esac
MOCK
  chmod +x "${bin}/mock"
  local cmd
  for cmd in node hostname nginx apt-get systemctl curl git npm npx; do
    ln -s mock "${bin}/${cmd}"
  done
}

@test "deploy fetches both pinned commits and uses the pinned build layouts and routes" {
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_success
  run cat "${DASH_CALLS}"
  assert_line 'npm vervet ci --no-audit --no-fund'
  assert_line 'npm vervet run build -- --base /vervet/'
  assert_line 'npm hotwash/web ci --no-audit --no-fund'
  assert_line 'npm hotwash/web run build -- --base /hotwash/'
  run cat "${DASH_ROOT}/etc/systemd/system/s3-vervet.service"
  assert_line "WorkingDirectory=${DASH_ROOT}/apps/vervet"
  assert_line --partial 'preview -- --base /vervet/ --port 5174'
  run cat "${DASH_ROOT}/etc/systemd/system/s3-hotwash.service"
  assert_line "WorkingDirectory=${DASH_ROOT}/apps/hotwash/web"
  assert_line --partial 'preview -- --base /hotwash/ --port 5177'
  run jq -er '.vervet_url, .hotwash_url' "${SOC_STATE_DIR}/state/dashboards.json"
  assert_success
  assert_line 'http://192.0.2.10/vervet/'
  assert_line 'http://192.0.2.10/hotwash/'
  run env MOCK_ACTIVE=1 bash "${REPO_ROOT}/scripts/components/dashboards/verify.sh"
  assert_success
  run cat "${DASH_CALLS}"
  assert_line 'http://localhost/vervet/'
  assert_line 'http://localhost/hotwash/'
}

@test "a mismatched checkout fails before either dashboard builds" {
  export MOCK_MISMATCH=hotwash
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Hotwash checkout does not match its pinned commit'
  run grep -E '^(npm|npx) ' "${DASH_CALLS}"
  assert_failure
  run jq -er .status "${SOC_STATE_DIR}/state/dashboards.json"
  assert_output failed
}

@test "an unreadable checkout fails before either dashboard builds" {
  export MOCK_UNREADABLE=vervet
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Vervet checkout does not match its pinned commit'
  run grep -E '^(npm|npx) ' "${DASH_CALLS}"
  assert_failure
}

@test "a rerun skips builds only for running services at the recorded pins" {
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_success
  : > "${DASH_CALLS}"
  export MOCK_ACTIVE=1
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_success
  assert_output --partial 'all services already running at pinned commits'
  run grep -E '(fetch|^npm |^npx )' "${DASH_CALLS}"
  assert_failure

  export MOCK_MISMATCH=hotwash
  run bash "${BATS_TEST_TMPDIR}/deploy.sh"
  assert_failure
  assert_output --partial 'Hotwash checkout does not match its pinned commit'
}
