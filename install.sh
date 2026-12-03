#!/usr/bin/env bash
# Repo-root entry point. A local checkout runs its own installer.
# Standalone bootstrap mode fetches a revision into a private checkout.

set -euo pipefail

LOCAL_CACHE="/var/lib/soc-stack/repo"
readonly LOCAL_CACHE

if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  WRAPPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || WRAPPER_DIR=""
  if [[ -n "${WRAPPER_DIR}" && -f "${WRAPPER_DIR}/scripts/install.sh" ]]; then
    exec bash "${WRAPPER_DIR}/scripts/install.sh" "$@"
  fi
fi

REPO_URL="${SOC_STACK_REPO_URL:-https://github.com/lidless-labs/soc-stack.git}"
REPO_REF="${SOC_STACK_REPO_REF:-main}"
REPO_COMMIT="${SOC_STACK_REPO_COMMIT-}"

if [[ ! "${REPO_REF}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_./-]*$ ]]; then
  echo "[install.sh] Invalid SOC_STACK_REPO_REF. Use a branch, tag, or full commit SHA." >&2
  exit 1
fi

if [[ -v SOC_STACK_REPO_COMMIT && ! "${REPO_COMMIT}" =~ ^[0-9a-fA-F]{40}$ ]]; then
  echo "[install.sh] Invalid SOC_STACK_REPO_COMMIT. Use a 40-digit hexadecimal commit SHA." >&2
  exit 1
fi

STATE_DIR="${LOCAL_CACHE%/*}"
BOOTSTRAP_PARENT="${STATE_DIR}/bootstrap"
if [[ -L "${STATE_DIR}" || -L "${LOCAL_CACHE}" || -L "${BOOTSTRAP_PARENT}" ]]; then
  echo "[install.sh] Refusing to use a bootstrap path through a symbolic link." >&2
  exit 1
fi

(umask 0022; mkdir -p -- "${STATE_DIR}")
read -r STATE_OWNER STATE_MODE < <(stat -c '%u %a' -- "${STATE_DIR}")
if [[ "${STATE_OWNER}" != "${EUID}" ]] || (( (8#${STATE_MODE} & 0022) != 0 )); then
  echo "[install.sh] Bootstrap requires an installer-owned state directory without group or other write access." >&2
  exit 1
fi

(umask 0077; mkdir -p -- "${BOOTSTRAP_PARENT}")
if [[ "$(stat -c '%u:%a' -- "${BOOTSTRAP_PARENT}")" != "${EUID}:700" ]]; then
  echo "[install.sh] Bootstrap requires an installer-owned private directory (mode 0700)." >&2
  exit 1
fi

CHECKOUT="$(mktemp -d -- "${BOOTSTRAP_PARENT}/checkout.XXXXXXXX")"
trap 'rm -rf -- "${CHECKOUT}"' EXIT

# Drop every inherited Git variable so the caller's environment cannot change
# how the bootstrap fetches, checks out or verifies the installer.
while IFS= read -r git_var; do
  unset "${git_var}"
done < <(compgen -e -X '!GIT_*')
unset git_var

bootstrap_git() (
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false -C "${CHECKOUT}" "$@"
)

echo "[install.sh] bootstrapping soc-stack (ref ${REPO_REF})"
bootstrap_git init --quiet --template=
bootstrap_git fetch --quiet --depth 1 --no-tags -- "${REPO_URL}" "${REPO_REF}"
bootstrap_git checkout --quiet --detach FETCH_HEAD

if [[ -n "${REPO_COMMIT}" ]]; then
  HEAD_COMMIT="$(bootstrap_git rev-parse --verify HEAD)"
  if [[ "${HEAD_COMMIT}" != "${REPO_COMMIT,,}" ]]; then
    echo "[install.sh] Checked-out HEAD does not match SOC_STACK_REPO_COMMIT." >&2
    exit 1
  fi
fi

STATUS="$(bootstrap_git status --porcelain --ignored --untracked-files=all)"
if [[ -n "${STATUS}" ]]; then
  echo "[install.sh] Refusing to run from a bootstrap checkout with local changes." >&2
  exit 1
fi

CHECKOUT_ROOT="$(realpath -e -- "${CHECKOUT}")"
INSTALLER="$(realpath -e -- "${CHECKOUT}/scripts/install.sh")"
if [[ "${INSTALLER}" != "${CHECKOUT_ROOT}/"* || ! -f "${INSTALLER}" ]]; then
  echo "[install.sh] Bootstrap installer must be a file within the checkout." >&2
  exit 1
fi

# Keep the wrapper alive to remove the temporary checkout after the installer exits.
( exec bash "${INSTALLER}" "$@" )
