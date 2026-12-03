#!/usr/bin/env bats

load helpers/load.bash

setup() {
  export HOST_FIXTURE="${BATS_TEST_TMPDIR}/host"
  export SETUP_CALLS="${BATS_TEST_TMPDIR}/setup-calls"
  mkdir -p "${HOST_FIXTURE}"/{bin,etc/ssh/sshd_config.d,etc/sudoers.d,etc/cron.d,usr/local/sbin,usr/local/bin}
  export PATH="${HOST_FIXTURE}/bin:${PATH}"
  unset GITHUB_RUNNER_TOKEN

  # Redirect machine paths, including the old home-based authorization path.
  local legacy_ssh_dir=/home/gh-runner/.ssh
  sed -e 's/\${EUID}/0/g' \
    -e 's#APPROVED_CHECKOUT=.*#APPROVED_CHECKOUT="${REPO_ROOT}"#' \
    -e 's#=/var/lib/soc-stack-ci#="${HOST_FIXTURE}/ci"#' \
    -e 's#="/etc/ssh"#="${HOST_FIXTURE}/etc/ssh"#' \
    -e 's#/etc/sudoers.d/#${HOST_FIXTURE}/etc/sudoers.d/#g' \
    -e 's#/etc/cron.d/#${HOST_FIXTURE}/etc/cron.d/#g' \
    -e 's# /usr/local/sbin/soc-stack-ci-host$# "${HOST_FIXTURE}/usr/local/sbin/soc-stack-ci-host"#' \
    -e 's# /usr/local/bin/soc-stack-test-reaper.sh$# "${HOST_FIXTURE}/usr/local/bin/soc-stack-test-reaper.sh"#' \
    -e "s#${legacy_ssh_dir//./[.]}#\${HOST_FIXTURE}/runner-home/.ssh#g" \
    "${REPO_ROOT}/tools/setup-ci-runner.sh" > "${HOST_FIXTURE}/setup.sh"

  cat > "${HOST_FIXTURE}/bin/provision-mock" <<'MOCK'
#!/usr/bin/env bash
set -eu
cmd="${0##*/}"
printf '%s %s\n' "${cmd}" "$*" >> "${SETUP_CALLS}"
case "${cmd}" in
  id) exit 0 ;;
  pct)
    [[ "$1 $3 $4 $5 $8" == 'exec -- bash -ec .ssh/id_ed25519' ]] || exit 96
    printf 'ssh-ed25519 AAAAFIXTURE\n'
    ;;
  sshd)
    if [[ "${SSHD_CHECK_FAIL:-0}" == 1 ]]; then exit 1; fi
    if [[ "$1" == -T ]]; then
      printf 'AuthorizedKeysFile %s/etc/ssh/soc-stack-authorized-keys/gh-runner\n' "${HOST_FIXTURE}"
    fi
    ;;
  install)
    # Model the operations used by the bootstrap without invoking host install.
    directory=0
    mode=
    while (( $# )); do
      case "$1" in
        -d) directory=1; shift ;;
        -m) mode="$2"; shift 2 ;;
        -o|-g) [[ "$2" == root ]] || exit 97; shift 2 ;;
        -*) exit 97 ;;
        *) break ;;
      esac
    done
    dest="${!#}"
    [[ -n "${mode}" && "${dest}" == "${HOST_FIXTURE}/"* &&
       "${dest}" != "${HOST_FIXTURE}/runner-home/"* ]] || exit 97
    if (( directory )); then
      [[ $# -eq 1 ]] || exit 97
      mkdir -p -- "${dest}"
    else
      [[ $# -eq 2 ]] || exit 97
      if [[ "$1" == /dev/stdin ]]; then
        cat > "${dest}"
      else
        cat -- "$1" > "${dest}"
      fi
    fi
    chmod -- "${mode}" "${dest}"
    ;;
  *) ;;
esac
MOCK
  chmod +x "${HOST_FIXTURE}/bin/provision-mock"
  for cmd in pct id sshd install visudo systemctl useradd; do
    ln -s provision-mock "${HOST_FIXTURE}/bin/${cmd}"
  done
}

@test "SSH authorization uses root-owned paths and leaves the runner home alone" {
  mkdir -p "${HOST_FIXTURE}/runner-home/.ssh"
  printf 'home fixture\n' > "${HOST_FIXTURE}/runner-home/.ssh/authorized_keys"
  run bash "${HOST_FIXTURE}/setup.sh" --authorize-ssh
  assert_success
  key="${HOST_FIXTURE}/etc/ssh/soc-stack-authorized-keys/gh-runner"
  grep -Fxq 'ssh-ed25519 AAAAFIXTURE' "${key}"
  [ "$(cat "${HOST_FIXTURE}/runner-home/.ssh/authorized_keys")" = 'home fixture' ]
  grep -Fxq "install -d -o root -g root -m 0755 ${key%/*}" "${SETUP_CALLS}"
  grep -Fxq "install -o root -g root -m 0644 /dev/stdin ${key}" "${SETUP_CALLS}"
  grep -Fxq "  AuthorizedKeysFile ${key}" "${HOST_FIXTURE}/etc/ssh/sshd_config.d/00-soc-stack-runner.conf"
  grep -Fxq 'systemctl reload ssh' "${SETUP_CALLS}"
  ! grep -Fq "${HOST_FIXTURE}/runner-home/" "${SETUP_CALLS}"
}

@test "wrapper upgrade needs neither registration token nor SSH provisioning" {
  run bash "${HOST_FIXTURE}/setup.sh" --upgrade-wrapper
  assert_success
  [ -x "${HOST_FIXTURE}/usr/local/sbin/soc-stack-ci-host" ]
  [ -f "${HOST_FIXTURE}/etc/sudoers.d/gh-runner-soc-stack" ]
  [ -f "${HOST_FIXTURE}/etc/cron.d/soc-stack-test-reaper" ]
  ! grep -Eq '^(pct|sshd|systemctl|useradd) ' "${SETUP_CALLS}"
}

@test "SSH authorization restores the prior drop-in if sshd validation fails" {
  export SSHD_CHECK_FAIL=1
  dropin="${HOST_FIXTURE}/etc/ssh/sshd_config.d/00-soc-stack-runner.conf"
  printf 'previous config\n' > "${dropin}"
  run bash "${HOST_FIXTURE}/setup.sh" --authorize-ssh
  assert_failure
  assert_output --partial 'did not pass sshd validation'
  [ "$(cat "${dropin}")" = 'previous config' ]
  grep -Fxq 'sshd -t' "${SETUP_CALLS}"
  ! grep -Eq '^(sshd -T |systemctl )' "${SETUP_CALLS}"
}
