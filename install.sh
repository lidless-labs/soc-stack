#!/usr/bin/env bash
# Repo-root entry point. A local checkout runs its own installer.
# Standalone bootstrap mode fetches a revision into the host cache.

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

CACHE_PARENT="${LOCAL_CACHE%/*}"
if [[ -L "${CACHE_PARENT}" || -L "${LOCAL_CACHE}" || -L "${LOCAL_CACHE}/.git" ]]; then
  echo "[install.sh] Refusing to use a repository cache through a symbolic link." >&2
  exit 1
fi

echo "[install.sh] bootstrapping soc-stack (ref ${REPO_REF})"
mkdir -p -- "${CACHE_PARENT}"
if [[ ! -d "${LOCAL_CACHE}/.git" ]]; then
  rm -rf -- "${LOCAL_CACHE}"
  git init --quiet -- "${LOCAL_CACHE}"
fi

git -C "${LOCAL_CACHE}" fetch --quiet --depth 1 --no-tags -- "${REPO_URL}" "${REPO_REF}"
git -C "${LOCAL_CACHE}" checkout --quiet --force --detach FETCH_HEAD

if [[ -n "${REPO_COMMIT}" ]]; then
  HEAD_COMMIT="$(git -C "${LOCAL_CACHE}" rev-parse --verify HEAD)"
  if [[ "${HEAD_COMMIT}" != "${REPO_COMMIT,,}" ]]; then
    echo "[install.sh] Checked-out HEAD does not match SOC_STACK_REPO_COMMIT." >&2
    exit 1
  fi
fi

exec bash "${LOCAL_CACHE}/scripts/install.sh" "$@"
