#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export CI_FIXTURE="${BATS_TEST_TMPDIR}/host"
  export CALLS="${BATS_TEST_TMPDIR}/calls"
  export GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2
  export GITHUB_WORKSPACE="${REPO_ROOT}"
  export PROXMOX_HOST=192.0.2.10
  mkdir -p "${CI_FIXTURE}/bin" "${CI_FIXTURE}/configs"
  export PATH="${CI_FIXTURE}/bin:${PATH}"
  : > "${CALLS}"

  cat > "${CI_FIXTURE}/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
[[ "${SSH_FAIL:-0}" != 1 ]] || exit 255
shift
case "$1" in
  "sudo -n /usr/local/sbin/soc-stack-ci-host "*)
    printf '%s\n' "$1" >> "${CI_FIXTURE}/ssh-calls"
    bash -c "${1/sudo -n \/usr\/local\/sbin\/soc-stack-ci-host/bash ${CI_FIXTURE}\/ci-host.sh}"
    ;;
  "mkdir -p "*) exit 1 ;; # The base boot path must never reach rsync.
  *) bash -c "$1" ;;
esac
MOCK
  cat > "${CI_FIXTURE}/bin/pct" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "${CALLS}"
case "$1" in
  list)
    printf 'VMID Status\n'
    for conf in "${CI_FIXTURE}"/configs/*.conf; do
      [[ -f "${conf}" ]] || continue
      name="${conf##*/}"
      printf '%s stopped\n' "${name%.conf}"
    done
    ;;
  config)
    cat "${CI_FIXTURE}/configs/$2.conf"
    ;;
  status)
    [[ -f "${CI_FIXTURE}/configs/$2.conf" ]]
    echo 'status: stopped'
    ;;
  stop)
    ;;
  destroy)
    [[ "${DESTROY_FAIL:-}" != "$2" ]] || { echo 'mock destroy failed' >&2; exit 1; }
    rm -f "${CI_FIXTURE}/configs/$2.conf"
    ;;
  create)
    vmid="$2"
    [[ "${CREATE_FAIL:-0}" != 1 ]] || exit 1
    shift 3
    while (( $# )); do
      if [[ "$1" == "--tags" ]]; then
        echo "tags: $2"
        {
          echo "tags: $2"
          [[ "${OMIT_CTIME:-0}" == 1 ]] || echo 'meta: ctime=1700000000,uid=fixture'
        } > "${CI_FIXTURE}/configs/${vmid}.conf"
        break
      fi
      shift
    done
    ;;
  *) exit 64 ;;
esac
MOCK
  cat > "${CI_FIXTURE}/bin/pveversion" <<'MOCK'
#!/usr/bin/env bash
echo "pve-manager/${PVE_VERSION:-9.3.1}/fixture"
MOCK
  chmod +x "${CI_FIXTURE}/bin/"*
  # Redirect fixed host paths into the mock host.
  if [[ -f "${REPO_ROOT}/tools/soc-stack-ci-host.sh" ]]; then
    sed 's#^CI_ROOT=.*#CI_ROOT="${CI_FIXTURE}"#' \
      "${REPO_ROOT}/tools/soc-stack-ci-host.sh" > "${CI_FIXTURE}/ci-host.sh"
    sed 's#/etc/pve/lxc#${CI_FIXTURE}/configs#g' \
      "${REPO_ROOT}/tests/integration/destroy-test-env.sh" > "${CI_FIXTURE}/destroy-test-env.sh"
    cp "${REPO_ROOT}/scripts/lib/lxc.sh" "${CI_FIXTURE}/"
  fi
  sed -e 's#^CI_ROOT=.*#CI_ROOT="${CI_FIXTURE}"#' \
      -e 's#^LOG=.*#LOG="${CI_FIXTURE}/reaper.log"#' \
      -e 's#/etc/pve/lxc#${CI_FIXTURE}/configs#g' \
      "${REPO_ROOT}/tools/soc-stack-test-reaper.sh" > "${CI_FIXTURE}/reaper.sh"
}

seed_run() {
  export RUN_DIR="${CI_FIXTURE}/soc-stack-ci-gh-42-2-all"
  mkdir "${RUN_DIR}"
  for vmid in "$@"; do
    printf '%s 1700000000 soc-stack-ci-gh-42-2-all\n' "${vmid}"
  done > "${RUN_DIR}/vmids"
  printf '%s\n' "${RUN_DIR##*/}" > "${CI_FIXTURE}/active-run"
}

teardown_ci() {
  bash "${REPO_ROOT}/tests/integration/ci-helpers/teardown-test-env.sh" --all
}

@test "teardown removes only recorded VMIDs with this run's marker" {
  seed_run 9001 9002 9003
  printf 'hostname: other\n' > "${CI_FIXTURE}/configs/9001.conf"
  printf 'tags: soc-stack-abcdef;soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9002.conf"
  printf 'tags: soc-stack-ci-gh-42-20-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9003.conf"
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9004.conf"
  run teardown_ci
  assert_success
  [ -f "${CI_FIXTURE}/configs/9001.conf" ]
  [ ! -e "${CI_FIXTURE}/configs/9002.conf" ]
  [ -f "${CI_FIXTURE}/configs/9003.conf" ]
  [ -f "${CI_FIXTURE}/configs/9004.conf" ]
  [ ! -e "${RUN_DIR}" ]
  [ ! -e "${CI_FIXTURE}/active-run" ]
  [ "$(sed -n '/^destroy /p' "${CALLS}")" = 'destroy 9002' ]
}

@test "teardown surfaces a destroy failure and keeps the ledger for retry" {
  seed_run 9001 9002
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9001.conf"
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9002.conf"
  export DESTROY_FAIL=9001
  run teardown_ci
  assert_failure
  assert_output --partial 'mock destroy failed'
  [ -f "${RUN_DIR}/vmids" ]
  [ -f "${CI_FIXTURE}/active-run" ]
  [ ! -e "${CI_FIXTURE}/configs/9002.conf" ]
  unset DESTROY_FAIL
  run teardown_ci
  assert_success
  [ ! -e "${RUN_DIR}" ]
}

@test "teardown refuses a different run even when its ledger and guest still exist" {
  seed_run 9001
  local other_marker=soc-stack-ci-gh-43-2-all
  local other_dir="${CI_FIXTURE}/${other_marker}"
  mkdir "${other_dir}"
  printf '9002 1700000000 %s\n' "${other_marker}" > "${other_dir}/vmids"
  printf 'tags: %s\nmeta: ctime=1700000000\n' "${other_marker}" > "${CI_FIXTURE}/configs/9002.conf"

  export GITHUB_RUN_ID=43
  run teardown_ci
  assert_failure
  assert_output --partial 'does not match the active CI run'
  [ -f "${CI_FIXTURE}/configs/9002.conf" ]
  [ -f "${other_dir}/vmids" ]
  [ "$(cat "${CI_FIXTURE}/active-run")" = "${RUN_DIR##*/}" ]
  [ ! -s "${CALLS}" ]
}

@test "teardown refuses a completed run key when no active run is recorded" {
  run teardown_ci
  assert_failure
  assert_output --partial 'does not match the active CI run'
  [ ! -s "${CALLS}" ]
}

@test "teardown reports a stale active record whose workspace has already gone" {
  printf '%s\n' soc-stack-ci-gh-42-2-all > "${CI_FIXTURE}/active-run"
  run teardown_ci
  assert_failure
  assert_output --partial 'active CI run workspace is missing'
  [ ! -e "${CI_FIXTURE}/active-run" ]
  [ ! -s "${CALLS}" ]
}

@test "teardown propagates SSH failure" {
  export SSH_FAIL=1
  run teardown_ci
  assert_failure 255
}

@test "reaper requires a matching creation record, CI marker and stale configuration" {
  seed_run 9001 9003 9004 9100 9101
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000001\n' > "${CI_FIXTURE}/configs/9101.conf"
  printf 'hostname: unrelated\n' > "${CI_FIXTURE}/configs/9001.conf"
  printf 'tags: soc-stack-abcdef;soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9100.conf"
  printf 'tags: prefix-soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9003.conf"
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9004.conf"
  touch -d '2 hours ago' "${CI_FIXTURE}/configs/"{9001,9003,9100,9101}.conf
  run bash "${CI_FIXTURE}/reaper.sh"
  assert_success
  [ -f "${CI_FIXTURE}/configs/9001.conf" ]
  [ -f "${CI_FIXTURE}/configs/9003.conf" ]
  [ -f "${CI_FIXTURE}/configs/9004.conf" ]
  [ ! -e "${CI_FIXTURE}/configs/9100.conf" ]
  [ -f "${CI_FIXTURE}/configs/9101.conf" ]
  [ "$(sed -n '/^destroy /p' "${CALLS}")" = 'destroy 9100' ]
}

@test "reaper leaves a tagged and stale guest without a creation record alone" {
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9001.conf"
  touch -d '2 hours ago' "${CI_FIXTURE}/configs/9001.conf"
  run bash "${CI_FIXTURE}/reaper.sh"
  assert_success
  [ -f "${CI_FIXTURE}/configs/9001.conf" ]
  ! grep -q '^destroy ' "${CALLS}"
}

@test "reaper reports a failed destroy and continues to other stale guests" {
  seed_run 9001 9002
  printf 'tags: soc-stack-ci-gh-42-2-all\nmeta: ctime=1700000000\n' > "${CI_FIXTURE}/configs/9001.conf"
  cp "${CI_FIXTURE}/configs/9001.conf" "${CI_FIXTURE}/configs/9002.conf"
  touch -d '2 hours ago' "${CI_FIXTURE}/configs/"{9001,9002}.conf
  export DESTROY_FAIL=9001
  run bash "${CI_FIXTURE}/reaper.sh"
  assert_failure
  assert_output --partial 'mock destroy failed'
  [ ! -e "${CI_FIXTURE}/configs/9002.conf" ]
}

@test "the LXC create path sends both tags once and records only successful creates" {
  source_lib logging
  source_lib lxc
  export SOC_LXC_OWNER_TAG=soc-stack-abcdef SOC_CI_TAG=soc-stack-ci-gh-42-2-all
  export SOC_CI_VMIDS="${CI_FIXTURE}/vmids"
  : > "${SOC_CI_VMIDS}"
  run lxc_create 9001 s3-test template
  assert_success
  assert_output "tags: ${SOC_LXC_OWNER_TAG};${SOC_CI_TAG}"
  run lxc_has_tag 9001 "${SOC_LXC_OWNER_TAG}"
  assert_success
  awk '/^create / {
    for (i = 1; i <= NF; i++) if ($i == "--tags") count++
  } END { exit count != 1 }' "${CALLS}"
  [ "$(cat "${SOC_CI_VMIDS}")" = "9001 1700000000 ${SOC_CI_TAG}" ]
  run lxc_create 9001 s3-test template
  assert_failure
  [ "$(grep -c '^create ' "${CALLS}")" -eq 1 ]
  [ "$(cat "${SOC_CI_VMIDS}")" = "9001 1700000000 ${SOC_CI_TAG}" ]
  export CREATE_FAIL=1
  run lxc_create 9002 s3-test template
  assert_failure
  [ "$(cat "${SOC_CI_VMIDS}")" = "9001 1700000000 ${SOC_CI_TAG}" ]
  unset CREATE_FAIL
  export OMIT_CTIME=1
  run lxc_create 9003 s3-test template
  assert_failure
  assert_output --partial 'Missing creation timestamp'
  [ "$(cat "${SOC_CI_VMIDS}")" = "9001 1700000000 ${SOC_CI_TAG}" ]
}

seed_approved_checkout() {
  local checkout="${BATS_TEST_TMPDIR}/approved"
  mkdir -p "${checkout}/scripts/lib" "${checkout}/tests/integration"
  cp "${REPO_ROOT}/scripts/lib/"{logging.sh,json-out.sh,output_path.py} "${checkout}/scripts/lib/"
  cp "${REPO_ROOT}/tests/integration/assert-mcp.sh" "${checkout}/tests/integration/"
  cat > "${checkout}/scripts/install.sh" <<'MOCK'
set -eu
while (( $# )); do
  case "$1" in
    --ci-run-tag) tag="$2" ;;
    --state-dir) work_dir="$2" ;;
    --json-out) result="$2" ;;
    --include-secrets-json) include_secrets=1 ;;
  esac
  shift
done
printf 'tags: %s\nmeta: ctime=1700000000\n' "${tag}" > "${CI_FIXTURE}/configs/9001.conf"
printf '9001 1700000000 %s\n' "${tag}" > "${work_dir}/vmids"
mkdir -p "${work_dir}/state"
printf '{"status":"deployed"}\n' > "${work_dir}/state/wazuh.json"
if [[ "${MCP_FIXTURE:-0}" == 1 ]]; then
  jq -n --arg token "${MCP_TEST_CREDENTIAL:-}" '
    {status: "deployed", mcp_endpoints: [
      {name: "fixture", url: "http://192.0.2.20/sse", token: $token}
    ]}' > "${work_dir}/state/mcp.json"
fi
SOC_STATE_DIR="${work_dir}"
source scripts/lib/logging.sh
source scripts/lib/json-out.sh
emit_final_json "${result}" "${include_secrets:-0}"
echo 'approved install'
MOCK
  printf 'echo "mock assertion failed" >&2\nexit 7\n' > "${checkout}/tests/integration/assert-wazuh.sh"
  git -C "${checkout}" init -q
  git -C "${checkout}" add .
  git -C "${checkout}" -c user.name='Fixture' -c user.email='fixture@example.invalid' commit -qm fixture
  printf '%s\n' "${checkout}" > "${CI_FIXTURE}/approved-checkout"
  export GITHUB_WORKSPACE="${checkout}"
}

@test "boot and teardown share the run directory after a failed assertion" {
  seed_approved_checkout
  # Only the committed installer is approved, even when its working tree differs.
  printf 'exit 99\n' > "${GITHUB_WORKSPACE}/scripts/install.sh"
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure 7
  assert_output --partial 'approved install'
  assert_output --partial 'mock assertion failed'
  [ -d "${CI_FIXTURE}/soc-stack-ci-gh-42-2-wazuh/checkout" ]

  export GITHUB_RUN_ATTEMPT=3
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/teardown-test-env.sh" wazuh
  assert_failure
  assert_output --partial 'does not match the active CI run'
  [ -f "${CI_FIXTURE}/configs/9001.conf" ]

  export GITHUB_RUN_ATTEMPT=2
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/teardown-test-env.sh" wazuh
  assert_success
  [ ! -e "${CI_FIXTURE}/soc-stack-ci-gh-42-2-wazuh" ]
  [ ! -e "${CI_FIXTURE}/configs/9001.conf" ]
}

@test "boot refuses a second run until the active run is cleaned up" {
  seed_approved_checkout
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure 7
  [ "$(cat "${CI_FIXTURE}/active-run")" = soc-stack-ci-gh-42-2-wazuh ]

  export GITHUB_RUN_ATTEMPT=3
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure
  assert_output --partial 'An integration run is already active'
  [ ! -e "${CI_FIXTURE}/soc-stack-ci-gh-42-3-wazuh" ]

  export GITHUB_RUN_ATTEMPT=2
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/teardown-test-env.sh" wazuh
  assert_success
  [ ! -e "${CI_FIXTURE}/active-run" ]

  export GITHUB_RUN_ATTEMPT=3
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure 7
  [ "$(cat "${CI_FIXTURE}/active-run")" = soc-stack-ci-gh-42-3-wazuh ]
}

@test "boot rejects an unapproved revision before allocating any resources" {
  seed_approved_checkout
  export GITHUB_WORKSPACE="${REPO_ROOT}"
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure
  assert_output --partial 'CI revision must match HEAD'
  [ ! -s "${CALLS}" ]
  [ ! -e "${CI_FIXTURE}/soc-stack-ci-gh-42-2-wazuh" ]
}

@test "local boot and teardown correlate across processes in the same checkout" {
  seed_approved_checkout
  unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure 7
  grep -Ex 'tags: soc-stack-ci-local-[0-9a-f]{32}-wazuh' "${CI_FIXTURE}/configs/9001.conf"

  run bash "${REPO_ROOT}/tests/integration/ci-helpers/teardown-test-env.sh" wazuh
  assert_success
  [ ! -e "${CI_FIXTURE}/configs/9001.conf" ]
}

@test "boot refuses an older Proxmox host before allocating a guest" {
  seed_approved_checkout
  export PVE_VERSION=9.2.1
  run bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" wazuh
  assert_failure
  assert_output --partial 'CI requires Proxmox VE 9.3'
  [ ! -s "${CALLS}" ]
  [ ! -e "${CI_FIXTURE}/soc-stack-ci-gh-42-2-wazuh" ]
}

boot_ci() {
  bash "${REPO_ROOT}/tests/integration/ci-helpers/boot-test-env.sh" "$1"
}

seed_mcp_checkout() {
  seed_approved_checkout
  export MCP_FIXTURE=1
  export MCP_TEST_CREDENTIAL=fixture-value
  export RUN_DIR="${CI_FIXTURE}/soc-stack-ci-gh-42-2-mcp"
  cat > "${CI_FIXTURE}/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ "$*" != *"${MCP_TEST_CREDENTIAL}"* ]] || touch "${CI_FIXTURE}/credential-in-argv"
while (( $# )); do
  if [[ "$1" == --header && "$2" == @- ]]; then
    IFS= read -r header
    if [[ "${header}" == "Authorization: Bearer ${MCP_TEST_CREDENTIAL}" ]]; then
      echo 'authenticated' >> "${CI_FIXTURE}/http-calls"
      printf 200
      exit
    fi
    echo 'rejected header' >> "${CI_FIXTURE}/http-calls"
    printf 401
    exit
  fi
  shift
done
echo 'anonymous' >> "${CI_FIXTURE}/http-calls"
printf 401
MOCK
  printf '#!/bin/bash\nexit 0\n' > "${CI_FIXTURE}/bin/sleep"
  chmod +x "${CI_FIXTURE}/bin/curl" "${CI_FIXTURE}/bin/sleep"
}

@test "CI boot requests assertions for the same validated run and target" {
  seed_approved_checkout
  run boot_ci wazuh
  assert_failure 7
  [ "$(sed -n '2p' "${CI_FIXTURE}/ssh-calls")" =     'sudo -n /usr/local/sbin/soc-stack-ci-host assert wazuh gh-42-2' ]
}

@test "host refuses assertions for a run other than the active run" {
  seed_run
  run bash "${CI_FIXTURE}/ci-host.sh" assert all gh-43-2
  assert_failure 1
  assert_output 'Assertion request does not match the active CI run'
  [ ! -s "${CALLS}" ]
}

@test "host assertion keeps its input private and authenticates MCP through stdin" {
  seed_mcp_checkout
  # Inspect the actual file passed to the assertion while it is still open.
  mv "${CI_FIXTURE}/bin/curl" "${CI_FIXTURE}/bin/mock-curl"
  cat > "${CI_FIXTURE}/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -eu
for path in "${RUN_DIR}"/.assert-result.*; do
  [[ "$(stat -c %a "$path")" == 600 ]] || exit 2
  jq -e '.components[] | select(.name == "mcp") |
    .mcp_endpoints[0].token != "REDACTED"' "$path" >/dev/null
done
exec mock-curl "$@"
MOCK
  chmod +x "${CI_FIXTURE}/bin/curl"

  run boot_ci mcp
  assert_success
  [ "$(cat "${CI_FIXTURE}/http-calls")" = $'anonymous\nrejected header\nauthenticated' ]
  [ ! -e "${CI_FIXTURE}/credential-in-argv" ]
  refute_output --partial "${MCP_TEST_CREDENTIAL}"
  ! compgen -G "${RUN_DIR}/.assert-result.*"
}

@test "CI fails visibly before probing when an assertion credential is missing" {
  seed_mcp_checkout
  export MCP_TEST_CREDENTIAL=
  run boot_ci mcp
  assert_failure 1
  assert_output --partial 'mcp_endpoints with empty url or token: fixture'
  [ ! -e "${CI_FIXTURE}/http-calls" ]
}

@test "CI assertions pass while the result report stays redacted and private" {
  seed_mcp_checkout
  run boot_ci mcp
  assert_success
  [ "$(stat -c %a "${RUN_DIR}/result.json")" = 600 ]
  [ "$(jq -r '.components[] | select(.name == "mcp") |
    .mcp_endpoints[0].token' "${RUN_DIR}/result.json")" = REDACTED ]
}

@test "full-stack Cortex wiring probe reads TheHive auth from stdin" {
  seed_mcp_checkout
  cat > "${CI_FIXTURE}/bin/pct" <<'MOCK'
#!/bin/bash
[[ "$1" == exec ]]
MOCK
  cat > "${CI_FIXTURE}/bin/curl" <<'MOCK'
#!/bin/bash
[[ "$*" != *"${MCP_TEST_CREDENTIAL}"* ]] || exit 1
[[ "$*" == *'--header @-'* ]] || exit 1
IFS= read -r header
[[ "${header}" == "Authorization: Bearer ${MCP_TEST_CREDENTIAL}" ]] || exit 1
printf 'S3-CORTEX'
MOCK
  chmod +x "${CI_FIXTURE}/bin/pct" "${CI_FIXTURE}/bin/curl"
  jq -n --arg key "${MCP_TEST_CREDENTIAL}" '{
    components: [
      {name: "thehive-cortex", thehive: {url: "http://192.0.2.20", api_key: $key}},
      {name: "wazuh", lxc: {vmid: 9001}},
      {name: "zeek-suricata", lxc: {vmid: 9002}},
      {name: "mcp", lxc: {vmid: 9003}}
    ]
  }' > "${CI_FIXTURE}/integration-result.json"
  chmod 600 "${CI_FIXTURE}/integration-result.json"
  run bash "${REPO_ROOT}/tests/integration/assert-all-integrations.sh" "${CI_FIXTURE}/integration-result.json"
  assert_success
  assert_output --partial 'integrations: 5 pass, 0 fail'
}
