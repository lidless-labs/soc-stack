#!/usr/bin/env bash
# content-guard: allow infrastructure/root-path file
# content-guard: allow pii/home-path file
# tools/setup-ci-runner.sh
# One-shot bootstrap for the soc-stack CI runner on a Proxmox host.
# Existing runners can use --authorize-ssh or --upgrade-wrapper independently.
#
# What it does:
#   1. Creates an unprivileged LXC `gh-runner-soc-stack` (VMID 119 by default)
#      with Ubuntu 22.04, 4 GB RAM, 30 GB disk, 2 cores
#   2. Generates an ed25519 SSH key inside the LXC
#   3. Creates a `gh-runner` user on the Proxmox host with the LXC's public key
#      authorized, and a sudoers entry scoped to the root-owned CI wrapper
#   4. Installs the github-actions-runner inside the LXC
#   5. Drops a test reaper cron on the Proxmox host
#
# Required env (must be set before running):
#   GITHUB_RUNNER_TOKEN  - registration token from
#                         https://github.com/lidless-labs/soc-stack/settings/actions/runners/new
#   (optional) RUNNER_VMID  - VMID to use (default: 119)
#   (optional) RUNNER_BRIDGE - bridge for the runner LXC (default: vmbr0)
#   (optional) RUNNER_STORAGE - storage pool (default: local-lvm)

set -euo pipefail

VMID="${RUNNER_VMID:-119}"
BRIDGE="${RUNNER_BRIDGE:-vmbr0}"
STORAGE="${RUNNER_STORAGE:-local-lvm}"
HOSTNAME="gh-runner-soc-stack"
ROOT_KEY_RELATIVE=.ssh/id_ed25519
RUNNER_SSH_DIR=/home/runner/.ssh
RUNNER_DIR=/home/runner/actions-runner

[[ ${EUID} -eq 0 ]] || { echo "must run as root on the Proxmox host" >&2; exit 1; }
log() { printf '[setup-ci-runner] %s\n' "$*"; }

read_runner_public_key() {
  pct exec "${VMID}" -- bash -ec 'cat -- ~root/"$1".pub' bash "${ROOT_KEY_RELATIVE}"
}

configure_runner_ssh() (
  local pubkey="$1" key_dir dropin scratch effective
  local ssh_dir
  ssh_dir="/etc/ssh"
  key_dir="${ssh_dir}/soc-stack-authorized-keys"
  dropin="${ssh_dir}/sshd_config.d/00-soc-stack-runner.conf"
  if [[ "${pubkey}" != "ssh-ed25519 "* || "${pubkey}" == *$'\n'* ]]; then
    echo 'Expected a single ed25519 runner public key' >&2
    exit 1
  fi
  scratch="$(mktemp -d)"
  trap 'rm -rf -- "${scratch}"' EXIT
  if [[ -f "${dropin}" ]]; then
    cp -- "${dropin}" "${scratch}/previous"
  fi
  install -d -o root -g root -m 0755 "${key_dir}"
  printf '%s\n' "${pubkey}" |
    install -o root -g root -m 0644 /dev/stdin "${key_dir}/gh-runner"
  printf 'Match User gh-runner\n  AuthorizedKeysFile %s\n' "${key_dir}/gh-runner" |
    install -o root -g root -m 0644 /dev/stdin "${dropin}"
  if sshd -t && effective="$(sshd -T -C user=gh-runner)" &&
     awk -v path="${key_dir}/gh-runner" '
       tolower($1) == "authorizedkeysfile" && NF == 2 && $2 == path { found = 1 }
       END { exit !found }
     ' <<< "${effective}"; then
    systemctl reload ssh
  else
    if [[ -f "${scratch}/previous" ]]; then
      install -o root -g root -m 0644 "${scratch}/previous" "${dropin}"
    else
      rm -f -- "${dropin}"
    fi
    echo 'Runner SSH authorization did not pass sshd validation' >&2
    exit 1
  fi
)

upgrade_wrapper() (
  local SUDOFILE CI_ROOT APPROVED_CHECKOUT sudo_tmp
  CI_ROOT=/var/lib/soc-stack-ci
  APPROVED_CHECKOUT=/root/soc-stack
  install -d -o root -g root -m 0700 "${CI_ROOT}"
  install -o root -g root -m 0755 "${APPROVED_CHECKOUT}/tools/soc-stack-ci-host.sh" /usr/local/sbin/soc-stack-ci-host
  install -o root -g root -m 0600 "${APPROVED_CHECKOUT}/tests/integration/destroy-test-env.sh" "${CI_ROOT}/destroy-test-env.sh"
  install -o root -g root -m 0600 "${APPROVED_CHECKOUT}/scripts/lib/lxc.sh" "${CI_ROOT}/lxc.sh"
  printf '%s\n' "${APPROVED_CHECKOUT}" |
    install -o root -g root -m 0600 /dev/stdin "${CI_ROOT}/approved-checkout"

  SUDOFILE="/etc/sudoers.d/gh-runner-soc-stack"
  sudo_tmp="$(mktemp)"
  trap 'rm -f -- "${sudo_tmp}"' EXIT
  cat > "${sudo_tmp}" <<'EOF'
# CI runner can invoke only the installed wrapper with its validated arguments.
Defaults!/usr/local/sbin/soc-stack-ci-host env_reset, secure_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
gh-runner ALL=(root) NOPASSWD:NOSETENV: /usr/local/sbin/soc-stack-ci-host
Defaults:gh-runner !requiretty
EOF
  visudo -c -f "${sudo_tmp}" >/dev/null
  install -o root -g root -m 0440 "${sudo_tmp}" "${SUDOFILE}"

  log "installing soc-stack-test-reaper.sh cron"
  install -o root -g root -m 0755 "${APPROVED_CHECKOUT}/tools/soc-stack-test-reaper.sh" /usr/local/bin/soc-stack-test-reaper.sh
  install -o root -g root -m 0644 /dev/stdin /etc/cron.d/soc-stack-test-reaper <<'EOF'
# Reap stale LXCs whose CI tag and creation timestamp match the run record.
*/15 * * * * root /usr/local/bin/soc-stack-test-reaper.sh >/dev/null
EOF
)

case "$#:${1:-}" in
  1:--upgrade-wrapper)
    upgrade_wrapper
    exit 0
    ;;
  1:--authorize-ssh)
    id gh-runner >/dev/null
    pubkey="$(read_runner_public_key)"
    configure_runner_ssh "${pubkey}"
    exit 0
    ;;
  0:) ;;
  *) echo 'usage: setup-ci-runner.sh [--authorize-ssh|--upgrade-wrapper]' >&2; exit 64 ;;
esac

if [[ -z "${GITHUB_RUNNER_TOKEN:-}" ]]; then
  cat <<EOF >&2
GITHUB_RUNNER_TOKEN env var is required.
Get a token here (it expires in 1 hour):
  https://github.com/lidless-labs/soc-stack/settings/actions/runners/new
Then:
  export GITHUB_RUNNER_TOKEN=<token>
  sudo -E bash tools/setup-ci-runner.sh
EOF
  exit 1
fi

command -v pct >/dev/null || { echo "pct not found - not a Proxmox host?" >&2; exit 1; }

# ---- 1. Create the LXC ----
if pct status "${VMID}" >/dev/null 2>&1; then
  log "LXC ${VMID} already exists, skipping create"
else
  log "creating LXC ${VMID} (${HOSTNAME}) on ${BRIDGE}/${STORAGE}"
  TEMPLATE="$(pveam list local | awk '/ubuntu-22.04/{print $1; exit}')"
  if [[ -z "${TEMPLATE}" ]]; then
    log "downloading Ubuntu 22.04 template"
    pveam update >/dev/null 2>&1 || true
    pveam download local ubuntu-22.04-standard_22.04-1_amd64.tar.zst
    TEMPLATE="local:vztmpl/ubuntu-22.04-standard_22.04-1_amd64.tar.zst"
  fi

  ROOTPW="$(LC_ALL=C tr -dc 'A-Za-z0-9_+=.-' </dev/urandom | head -c 24)"
  pct create "${VMID}" "${TEMPLATE}" \
    --hostname "${HOSTNAME}" \
    --memory 4096 --cores 2 \
    --rootfs "${STORAGE}:30" \
    --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp" \
    --unprivileged 1 --features nesting=1 \
    --onboot 1 --start 0 \
    --password "${ROOTPW}"
  pct start "${VMID}"
  log "LXC ${VMID} created and started"
fi

# Wait for network
log "waiting for LXC network"
for _ in $(seq 1 60); do
  if pct exec "${VMID}" -- ping -c1 -W2 8.8.8.8 >/dev/null 2>&1; then break; fi
  sleep 2
done

# ---- 2. SSH key inside the LXC ----
pct exec "${VMID}" -- bash -ec '
  key=~root/"$1"
  if [[ ! -f "${key}" ]]; then
    install -d -m 0700 "${key%/*}"
    ssh-keygen -t ed25519 -N "" -f "${key}" -C "$2"
  fi
' bash "${ROOT_KEY_RELATIVE}" "gh-runner-soc-stack@$(hostname)"
RUNNER_PUBKEY="$(read_runner_public_key)"

# ---- 3. gh-runner user on the Proxmox host ----
if ! id gh-runner >/dev/null 2>&1; then
  log "creating gh-runner user on Proxmox host"
  useradd -m -s /bin/bash -c "GitHub Actions runner for soc-stack" gh-runner
fi
configure_runner_ssh "${RUNNER_PUBKEY}"
upgrade_wrapper

# ---- 3b. SSH plumbing for the `runner` user inside the LXC ----
PROXMOX_HOST_IP="$(hostname -I | awk '{print $1}')"
log "wiring SSH from runner user to ${PROXMOX_HOST_IP} (alias 'proxmox')"

# /etc/hosts inside the runner LXC (idempotent)
if ! pct exec "${VMID}" -- grep -qE "^[0-9.]+[[:space:]]+proxmox([[:space:]]|\$)" /etc/hosts; then
  pct exec "${VMID}" -- bash -c "echo '${PROXMOX_HOST_IP} proxmox' >> /etc/hosts"
fi

# Write the client key and config with runner privileges.
pct exec "${VMID}" -- bash -s -- "${ROOT_KEY_RELATIVE}" "${RUNNER_SSH_DIR}" <<'GUEST'
set -euo pipefail
root_key=~root/"$1"
ssh_dir="$2"
id runner >/dev/null 2>&1 || useradd -m -s /bin/bash runner
runuser -u runner -- install -d -m 0700 "${ssh_dir}"
write_runner_file() {
  runuser -u runner -- bash -ec '
    tmp="$(mktemp -- "$1.XXXXXXXX")"
    trap "rm -f -- \"\$tmp\"" EXIT
    cat > "$tmp"
    chmod "$2" "$tmp"
    mv -fT -- "$tmp" "$1"
  ' bash "$@"
}
write_runner_file "${ssh_dir}/id_ed25519" 0600 < "${root_key}"
write_runner_file "${ssh_dir}/id_ed25519.pub" 0644 < "${root_key}.pub"
write_runner_file "${ssh_dir}/config" 0600 <<SSHEOF
Host proxmox
  HostName proxmox
  User gh-runner
  IdentityFile ${ssh_dir}/id_ed25519
  StrictHostKeyChecking accept-new
SSHEOF
GUEST

# ---- 4. github-actions-runner inside the LXC ----
if ! pct exec "${VMID}" -- runuser -u runner -- test -f "${RUNNER_DIR}/.runner"; then
  log "installing github-actions-runner inside LXC ${VMID}"
  pct exec "${VMID}" -- bash -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl jq tar libicu70 rsync git
  '
  pct exec "${VMID}" -- runuser -u runner -- bash -ec '
    install -d -m 0755 "$1"
    cd "$1"
    LATEST=$(curl -s https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed s/v//)
    curl -fsSLO https://github.com/actions/runner/releases/download/v${LATEST}/actions-runner-linux-x64-${LATEST}.tar.gz
    tar xzf actions-runner-linux-x64-${LATEST}.tar.gz
    rm actions-runner-linux-x64-${LATEST}.tar.gz
  ' bash "${RUNNER_DIR}"
  RUNNER_NAME="soc-stack-$(hostname)"
  pct exec "${VMID}" -- runuser -u runner -- bash -ec '
    cd "$1"
    ./config.sh --unattended --replace \
      --url https://github.com/lidless-labs/soc-stack \
      --token "$2" \
      --name "$3" \
      --labels self-hosted,soc-stack,proxmox \
      --work _work
  ' bash "${RUNNER_DIR}" "${GITHUB_RUNNER_TOKEN}" "${RUNNER_NAME}"
fi

# Leave the upstream service in place on runners configured before this bootstrap.
if ! pct exec "${VMID}" -- systemctl is-enabled soc-stack-runner.service >/dev/null 2>&1 &&
   ! pct exec "${VMID}" -- runuser -u runner -- test -s "${RUNNER_DIR}/.service"; then
  pct exec "${VMID}" -- runuser -u runner -- bash -ec '
    cd "$1"
    install -m 0755 bin/runsvc.sh runsvc.sh
  ' bash "${RUNNER_DIR}"
  pct exec "${VMID}" -- bash -s -- "${RUNNER_DIR}" <<'GUEST'
set -euo pipefail
runner_dir="$1"
install -o root -g root -m 0644 /dev/stdin /etc/systemd/system/soc-stack-runner.service <<UNIT
[Unit]
Description=SOC Stack GitHub Actions runner
After=network-online.target

[Service]
User=runner
WorkingDirectory=${runner_dir}
ExecStart=${runner_dir}/runsvc.sh
KillMode=process
KillSignal=SIGTERM
TimeoutStopSec=5min

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now soc-stack-runner.service
GUEST
fi

log "done. runner LXC=${VMID}, labels=[self-hosted,soc-stack,proxmox]"
log "verify: gh api repos/lidless-labs/soc-stack/actions/runners --jq '.runners[] | {name, status, labels: [.labels[].name]}'"
