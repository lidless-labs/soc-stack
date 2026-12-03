#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export SOC_STATE_DIR="${BATS_TEST_TMPDIR}/install"
  export SOC_LOG_FILE="${BATS_TEST_TMPDIR}/soc-stack.log"
  source "${REPO_ROOT}/scripts/install.sh"
  OPT_STATE_DIR="${SOC_STATE_DIR}"
  OPT_LOG_FILE="${SOC_LOG_FILE}"
  source_libs

  # Use the real orchestration, state, and LXC helpers with no host access.
  source_libs() {
    export SOC_STATE_DIR="${OPT_STATE_DIR}"
    export SOC_SECRETS_DIR="${SOC_STATE_DIR}/secrets"
  }
  check_root() { :; }
  check_proxmox_version() { :; }
  bootstrap_deps() { :; }
  check_deps() { :; }
  check_bridge() { :; }
  check_storage() { :; }
  qm() {
    echo VMID
    [[ "${FAIL_STEP}" != qm-list ]]
  }
  resolve_template() {
    [[ "${FAIL_STEP}" != template ]] || return 1
    echo 'local:vztmpl/mock.tar.zst'
  }
  sleep() { :; }
  gen_password() {
    [[ "${FAIL_STEP}" != password ]] || return 1
    # Fresh values make a mistaken credential rotation observable.
    printf '%024d' "$(wc -l < "${PCT_CALLS}")"
  }

  COMPONENTS_KNOWN=(example)
  COMPONENTS_DIR="${BATS_TEST_TMPDIR}/components"
  mkdir -p "${COMPONENTS_DIR}/example" "${SOC_STATE_DIR}" "${BATS_TEST_TMPDIR}/guests"
  printf '#!/usr/bin/env bash\necho --cores 1\n' > "${COMPONENTS_DIR}/example/lxc-spec.sh"
  chmod +x "${COMPONENTS_DIR}/example/lxc-spec.sh"
  touch "${COMPONENTS_DIR}/example/"{deploy.sh,verify.sh,shared.lib.sh}
  PCT_CALLS="${BATS_TEST_TMPDIR}/pct-calls"
  touch "${PCT_CALLS}"
  FAIL_STEP=""
  GUEST_STATUS=deployed
}

pct() {
  local guest="${BATS_TEST_TMPDIR}/guests/${2:-}"
  # Record action and VMID without capturing the password argument.
  printf '%s %s\n' "$1" "${2:-}" >> "${PCT_CALLS}"
  local credential file arg
  for file in "${SOC_SECRETS_DIR}/.pending/"*.txt "${SOC_SECRETS_DIR}/example-lxc-root.txt"; do
    [[ -s "${file}" ]] || continue
    credential="$(cat "${file}")"
    for arg in "$@"; do
      if [[ "${arg}" == *"${credential}"* ]]; then
        touch "${BATS_TEST_TMPDIR}/credential-in-pct-argv"
      fi
    done
  done
  case "$1" in
    list)
      echo VMID
      local config
      for config in "${BATS_TEST_TMPDIR}/guests/"*; do
        [[ -f "${config}" ]] && printf '%s %s\n' "${config##*/}" running
      done
      [[ "${FAIL_STEP}" != pct-list ]]
      ;;
    status)
      [[ -f "${guest}" && "${FAIL_STEP}" != status ]] || return 1
      if [[ "${FAIL_STEP}" == start ]]; then echo 'status: stopped'
      else echo 'status: running'; fi
      ;;
    config) cat "${guest}" ;;
    create)
      [[ "${FAIL_STEP}" != create && ! -f "${guest}" ]] || return 1
      shift 3
      local tags="" hostname=""
      while (( $# )); do
        case "$1" in
          --tags) [[ -z "${tags}" ]] || return 1; tags="$2" ;;
          --hostname) hostname="$2" ;;
        esac
        shift
      done
      printf 'hostname: %s\ntags: extra;%s\nmeta: ctime=1700000000\n' "${hostname}" "${tags}" > "${guest}"
      # Record whether a credential was already on disk at create time.
      for file in "${SOC_SECRETS_DIR}/.pending/"*.txt; do
        if [[ -s "${file}" ]]; then
          touch "${BATS_TEST_TMPDIR}/credential-before-create"
        fi
      done
      ;;
    start) [[ "${FAIL_STEP}" != start ]] ;;
    push)
      [[ "${FAIL_STEP}" != push || "$3" != */shared.lib.sh ]]
      ;;
    pull)
      [[ "${FAIL_STEP}" != pull ]] || return 1
      printf '{"status":"%s","url":"http://192.0.2.10"}\n' "${GUEST_STATUS}" > "$4"
      ;;
    exec)
      case "$4" in
        install) [[ "${FAIL_STEP}" != mkdir ]] ;;
        ping) [[ "${FAIL_STEP}" != ping ]] ;;
        chpasswd)
          printf '%s\n' "$2" >> "${BATS_TEST_TMPDIR}/chpasswd-calls"
          local input
          IFS= read -r input || return 1
          [[ "${input}" == "root:$(get_secret example-lxc-root)" && "${input}" != root: ]] || return 1
          [[ "${FAIL_STEP}" != chpasswd ]]
          ;;
        env) [[ "${FAIL_STEP}" != deploy ]] ;;
        test) [[ "${FAIL_STEP}" != missing-state ]] ;;
        bash)
          if [[ "$5" == */example-verify.sh ]]; then
            [[ "${FAIL_STEP}" != verify ]] || return 1
            [[ "$(state_get example status)" != deployed || "${FAIL_STEP}" != early-status ]]
          fi
          ;;
        hostname) echo 192.0.2.10 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

run_install() {
  main --components example --vmid-start 7000 --non-interactive --no-integrate \
    --state-dir "${SOC_STATE_DIR}" --log-file "${SOC_LOG_FILE}" \
    --json-out "${BATS_TEST_TMPDIR}/result.json" \
    --mcp-config-out "${BATS_TEST_TMPDIR}/mcp.json" --navigator-out "" "$@"
}

assert_failed_install() {
  assert_failure 3
  [[ "$(state_get example status)" == failed ]]
}

@test "failed create stops before start, push, or exec" {
  FAIL_STEP=create
  run run_install
  refute_line --partial 'deployed successfully'
  [[ "$(tail -1 "${PCT_CALLS}")" == 'create 7000' ]]
  assert_failed_install
  [[ ! -e "${SOC_SECRETS_DIR}/example-lxc-root.txt" ]]
}

@test "VMID collision between allocation and create leaves unowned guest untouched" {
  next_vmid() { echo 7000; }
  echo 'tags: unrelated' > "${BATS_TEST_TMPDIR}/guests/7000"
  run run_install
  [[ "$(cat "${PCT_CALLS}")" == 'status 7000' ]]
  assert_failed_install
  [[ ! -e "${SOC_SECRETS_DIR}/example-lxc-root.txt" ]]
}

@test "CI install records both ownership tags and refuses to reuse the existing guest" {
  local ci_tag=soc-stack-ci-gh-42-2-all owner_tag
  run run_install --ci-run-tag "${ci_tag}"
  assert_success
  owner_tag="$(state_get example lxc.owner_tag)"
  [[ "${owner_tag}" == soc-stack-* ]]
  lxc_has_tag 7000 "${owner_tag}" s3-example
  lxc_has_tag 7000 "${ci_tag}" s3-example
  [[ "$(cat "${SOC_STATE_DIR}/vmids")" == "7000 1700000000 ${ci_tag}" ]]

  : > "${PCT_CALLS}"
  run run_install --force --ci-run-tag "${ci_tag}"
  assert_failed_install
  assert_output --partial 'CI run cannot reuse recorded LXC 7000'
  [[ "$(cat "${PCT_CALLS}")" == 'status 7000' ]]
  [[ "$(cat "${SOC_STATE_DIR}/vmids")" == "7000 1700000000 ${ci_tag}" ]]
}

@test "failed start preserves allocation and stops before guest exec" {
  FAIL_STEP=start
  run run_install
  [[ "$(tail -1 "${PCT_CALLS}")" == 'start 7000' ]]
  assert_failed_install
  [[ "$(state_get example lxc.vmid)" == 7000 ]]
  [[ -n "$(state_get example lxc.owner_tag)" ]]
}

@test "network failure stops before script upload" {
  FAIL_STEP=ping
  run run_install
  assert_failed_install
  run grep -Eq '^push ' "${PCT_CALLS}"
  assert_failure 1
}

@test "guest directory creation failure stops before script upload" {
  FAIL_STEP=mkdir
  run run_install
  assert_failed_install
  run grep -Eq '^push ' "${PCT_CALLS}"
  assert_failure 1
}

@test "failed helper upload stops before publishing the deploy script" {
  FAIL_STEP=push
  run run_install
  [[ "$(grep -c '^push ' "${PCT_CALLS}")" == 1 ]]
  [[ "$(tail -1 "${PCT_CALLS}")" == 'push 7000' ]]
  assert_failed_install
}

@test "failed deploy retries on the recorded tagged guest with its original root credential" {
  FAIL_STEP=deploy
  run run_install
  assert_failed_install
  local original
  original="$(get_secret example-lxc-root)"
  FAIL_STEP=""
  run run_install
  assert_success
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
  [[ "$(state_get example lxc.vmid)" == 7000 ]]
  [[ "$(get_secret example-lxc-root)" == "${original}" && -n "${original}" ]]
}

@test "force redeploys the same tagged guest without needing a template" {
  run run_install
  assert_success
  FAIL_STEP=template
  run run_install --force
  assert_success
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
  [[ "$(state_get example lxc.vmid)" == 7000 ]]
}

@test "force refuses to reuse an existing guest with a different ownership tag" {
  run run_install
  assert_success
  echo 'tags: unrelated' > "${BATS_TEST_TMPDIR}/guests/7000"
  : > "${PCT_CALLS}"
  run run_install --force
  assert_failed_install
  run grep -Eq '^(create|start|exec|push|pull) ' "${PCT_CALLS}"
  assert_failure 1
}

@test "an unavailable recorded guest status does not trigger replacement" {
  run run_install
  assert_success
  FAIL_STEP=status
  : > "${PCT_CALLS}"
  run run_install --force
  assert_failed_install
  run grep -Eq '^(create|start|exec|push|pull) ' "${PCT_CALLS}"
  assert_failure 1
}

@test "a missing recorded guest gets a fresh allocation and marker" {
  run run_install
  assert_success
  local original_tag
  original_tag="$(state_get example lxc.owner_tag)"
  rm "${BATS_TEST_TMPDIR}/guests/7000"
  run run_install --force --vmid-start 7001
  assert_success
  assert_output --partial 'recorded LXC 7000 is missing'
  [[ "$(state_get example lxc.vmid)" == 7001 ]]
  [[ "$(state_get example lxc.owner_tag)" != "${original_tag}" ]]
}

@test "failed state pull stops before verify and retains the recorded allocation" {
  FAIL_STEP=pull
  run run_install
  [[ "$(tail -1 "${PCT_CALLS}")" == 'pull 7000' ]]
  assert_failed_install
  [[ "$(state_get example lxc.vmid)" == 7000 ]]
}

@test "missing guest state is a deployment failure" {
  FAIL_STEP=missing-state
  run run_install
  assert_failed_install
}

@test "orchestrator records deployed only after verify" {
  FAIL_STEP=early-status
  run run_install
  assert_success
  [[ "$(state_get example status)" == deployed ]]
}

@test "orchestrator sets deployed even when guest payload has a different status" {
  GUEST_STATUS=failed
  run run_install
  assert_success
  [[ "$(state_get example status)" == deployed ]]
}

@test "concurrent installer exits 6 before accessing Proxmox" {
  local fd
  exec {fd}>"${SOC_STATE_DIR}/.install.lock"
  flock "${fd}"
  run run_install
  assert_failure 6
  assert_output --partial 'another installer is already running'
  [[ ! -s "${PCT_CALLS}" ]]
}

@test "password generation failure stops before storing a credential or creating a guest" {
  FAIL_STEP=password
  run run_install
  assert_failed_install
  [[ ! -e "${SOC_SECRETS_DIR}/example-lxc-root.txt" ]]
  run grep -Eq '^create ' "${PCT_CALLS}"
  assert_failure 1
}

@test "failure to persist the VMID stops before any provisioning of the guest" {
  mv() {
    if [[ "${*: -1}" == "$(state_file example)" ]] &&
       jq -e '.lxc.vmid != null' "${*: -2:1}" >/dev/null; then
      return 1
    fi
    command mv "$@"
  }
  run run_install
  [[ "$(tail -1 "${PCT_CALLS}")" == 'create 7000' ]]
  assert_failed_install
}

@test "creation can carry both the component owner and CI run tags" {
  OPT_CI_TAG=soc-stack-ci-fixture
  run run_install
  assert_success
  local owner_tag
  owner_tag="$(state_get example lxc.owner_tag)"
  [[ -n "${owner_tag}" ]]
  grep -Fx "tags: extra;${owner_tag};soc-stack-ci-fixture" "${BATS_TEST_TMPDIR}/guests/7000"
}

@test "review: credential and ownership intent survive a failed VMID state write" {
  FAIL_STEP=allocation-write
  mv() {
    if [[ "${FAIL_STEP}" == allocation-write && "${*: -1}" == "$(state_file example)" ]] &&
       jq -e '.lxc.vmid != null' "${*: -2:1}" >/dev/null; then
      return 1
    fi
    command mv "$@"
  }
  run run_install
  assert_failed_install
  assert_output --partial 'could not record newly created LXC 7000'
  [[ -e "${BATS_TEST_TMPDIR}/credential-before-create" ]]
  [[ -z "$(state_get example lxc.vmid)" ]]
  local owner_tag original
  owner_tag="$(state_get .example-lxc-intent owner_tag)"
  original="$(SOC_SECRETS_DIR="${SOC_SECRETS_DIR}/.pending" get_secret "${owner_tag}")"

  FAIL_STEP=""
  local config="${BATS_TEST_TMPDIR}/guests/7000"
  sed -i 's/^hostname: s3-example$/hostname: unrelated/' "${config}"
  run run_install
  assert_failed_install
  assert_output --partial 'cannot verify ownership of recorded LXC 7000'
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
  sed -i 's/^hostname: unrelated$/hostname: s3-example/' "${config}"

  run run_install
  assert_success
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
  [[ "$(state_get example lxc.vmid)" == 7000 ]]
  [[ -n "${original}" && "$(get_secret example-lxc-root)" == "${original}" ]]
  [[ ! -e "$(state_file .example-lxc-intent)" ]]
}

@test "review: credential storage failure stops before guest creation" {
  store_secret() { return 1; }
  run run_install
  assert_failed_install
  run grep -Eq '^create ' "${PCT_CALLS}"
  assert_failure 1
}

@test "review: an allocated guest without a saved root credential fails on rerun" {
  run run_install
  assert_success
  rm -- "${SOC_SECRETS_DIR}/example-lxc-root.txt"
  run run_install
  assert_failed_install
  assert_output --partial 'missing saved root credential for LXC 7000'
  run run_install --force
  assert_failed_install
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
}

@test "review: force dry-run preserves state on an ownership mismatch" {
  state_set example status deployed
  state_set example lxc.vmid 7000
  echo 'tags: unrelated' > "${BATS_TEST_TMPDIR}/guests/7000"
  local before
  before="$(cat "$(state_file example)")"
  run run_install --force --dry-run
  assert_failure 3
  [[ "$(cat "$(state_file example)")" == "${before}" ]]
  [[ ! -e "${SOC_STATE_DIR}/.install.lock" && ! -e "${BATS_TEST_TMPDIR}/result.json" ]]
}

@test "review: successful dry-run skips integrations and dependency installs" {
  bootstrap_deps() { touch "${BATS_TEST_TMPDIR}/bootstrapped"; }
  integrate_all() { touch "${BATS_TEST_TMPDIR}/integrated"; }
  run run_install --dry-run
  assert_success
  [[ ! -e "${BATS_TEST_TMPDIR}/bootstrapped" && ! -e "${BATS_TEST_TMPDIR}/integrated" ]]
  [[ ! -e "${BATS_TEST_TMPDIR}/result.json" && ! -e "${SOC_STATE_DIR}/.install.lock" ]]
}

@test "review: an error listing containers aborts before allocating a VMID" {
  FAIL_STEP=pct-list
  run run_install
  assert_failed_install
  run grep -Eq '^create ' "${PCT_CALLS}"
  assert_failure 1
}

@test "review: an error listing VMs aborts before allocating a VMID" {
  FAIL_STEP=qm-list
  run run_install
  assert_failed_install
  run grep -Eq '^create ' "${PCT_CALLS}"
  assert_failure 1
}

@test "review: integration rejects an unowned target before invoking its script" {
  run run_install
  assert_success
  echo 'tags: unrelated' > "${BATS_TEST_TMPDIR}/guests/7000"
  printf '#!/usr/bin/env bash\ntouch "%s"\n' "${BATS_TEST_TMPDIR}/integrated" > "${COMPONENTS_DIR}/example/integrate.sh"
  chmod +x "${COMPONENTS_DIR}/example/integrate.sh"
  run integrate_all
  assert_failure
  [[ ! -e "${BATS_TEST_TMPDIR}/integrated" ]]
}

@test "daybreak: root password goes to chpasswd stdin and never to pct argv or logs" {
  run run_install
  assert_success
  [[ ! -e "${BATS_TEST_TMPDIR}/credential-in-pct-argv" ]]
  [[ "$(cat "${BATS_TEST_TMPDIR}/chpasswd-calls")" == 7000 ]]
  local root_password
  root_password="$(get_secret example-lxc-root)"
  [[ "${output}" != *"${root_password}"* ]]
  [[ "$(cat "${SOC_LOG_FILE}")" != *"${root_password}"* ]]
  run run_install --dry-run --force
  assert_success
  [[ "${output}" != *"${root_password}"* ]]
}

@test "daybreak: failed chpasswd stops deployment and retries against the same guest" {
  FAIL_STEP=chpasswd
  run run_install
  assert_failed_install
  assert_output --partial 'could not set root password for LXC 7000'
  [[ "$(cat "${BATS_TEST_TMPDIR}/chpasswd-calls")" == 7000 ]]
  [[ "$(state_get example lxc.root_password_pending)" == true ]]
  jq -e '.components[0].lxc | has("root_password_pending") | not' "${BATS_TEST_TMPDIR}/result.json"
  [[ "$(grep -c '^push ' "${PCT_CALLS}")" == 0 ]]

  FAIL_STEP=""
  run run_install
  assert_success
  [[ "$(grep -c '^create ' "${PCT_CALLS}")" == 1 ]]
  [[ "$(cat "${BATS_TEST_TMPDIR}/chpasswd-calls")" == $'7000\n7000' ]]

  run run_install --force
  assert_success
  [[ "$(cat "${BATS_TEST_TMPDIR}/chpasswd-calls")" == $'7000\n7000' ]]
}

@test "daybreak: new installer lock is private under umask 0002" {
  umask 0002
  local state_dir="${BATS_TEST_TMPDIR}/fresh"
  run run_install --state-dir "${state_dir}"
  assert_success
  [[ "$(stat -c '%a' "${state_dir}/.install.lock")" == 600 ]]
  [[ "$(stat -c '%a' "${state_dir}")" == 700 ]]
}

@test "daybreak: existing installer lock is hardened without replacing its inode" {
  umask 0002
  local lock="${SOC_STATE_DIR}/.install.lock" inode
  touch "${lock}"
  chmod 664 "${lock}"
  inode="$(stat -c '%i' "${lock}")"
  run run_install
  assert_success
  [[ "$(stat -c '%a' "${lock}")" == 600 ]]
  [[ "$(stat -c '%i' "${lock}")" == "${inode}" ]]
}
