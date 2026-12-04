#!/bin/bash
# Root-owned sudo entry point installed by setup-ci-runner.sh.
set -euo pipefail
umask 0077

CI_ROOT=/var/lib/soc-stack-ci

action="${1:-}"
target="${2:-}"
run_key="${3:-}"
case "${target}" in
  all|wazuh|thehive-cortex|misp|zeek-suricata|dashboards|mcp) ;;
  *) echo "invalid integration target" >&2; exit 64 ;;
esac
if [[ ! "${run_key}" =~ ^(gh-[0-9]{1,20}-[0-9]{1,10}|local-[0-9a-f]{32})$ ]]; then
  echo "invalid integration run key" >&2
  exit 64
fi
marker="soc-stack-ci-${run_key}-${target}"
active_file="${CI_ROOT}/active-run"

# Serialize deploy, assertions, teardown and reaping on this host.
exec 9>"${CI_ROOT}/cleanup.lock"
flock 9

assert_run() (
  local assertion_result component
  if [[ ! -f "${work_dir}/boot-complete" ]]; then
    echo 'The active CI run has not completed boot' >&2
    return 1
  fi

  # Keep the installer report redacted. Build the assertions' view from the
  # private component state, using file paths as jq arguments.
  assertion_result="$(mktemp "${work_dir}/.assert-result.XXXXXX")"
  trap 'rm -f -- "${assertion_result}"' EXIT
  if ! jq -ne '{components: [inputs | . + {
      name: (input_filename | split("/") | last | rtrimstr(".json"))
    }]}' "${work_dir}"/state/*.json > "${assertion_result}" 2>/dev/null; then
    echo 'Could not read component state for assertions' >&2
    exit 1
  fi

  cd "${work_dir}/checkout"
  if [[ "${target}" == all ]]; then
    for component in wazuh thehive-cortex misp zeek-suricata dashboards mcp; do
      bash "tests/integration/assert-${component}.sh" "${assertion_result}"
    done
    bash tests/integration/assert-all-integrations.sh "${assertion_result}"
  else
    bash "tests/integration/assert-${target}.sh" "${assertion_result}"
  fi
)

case "${action}" in
  assert|teardown)
    [[ $# -eq 3 ]] || exit 64
    # Any gh-runner process can name the active run. See the trust boundary
    # in docs/operations/ci.md.
    request=Teardown
    [[ "${action}" != assert ]] || request=Assertion
    if [[ ! -f "${active_file}" ]] || ! IFS= read -r active_marker < "${active_file}" ||
       [[ "${marker}" != "${active_marker}" ]]; then
      echo "${request} request does not match the active CI run" >&2
      exit 1
    fi
    work_dir="${CI_ROOT}/${active_marker}"
    if [[ "${action}" == assert ]]; then
      assert_run
      exit 0
    fi
    if [[ ! -d "${work_dir}" ]]; then
      rm -f -- "${active_file}"
      echo 'The active CI run workspace is missing' >&2
      exit 1
    fi
    bash "${CI_ROOT}/destroy-test-env.sh" "${work_dir}" "${active_marker}"
    rm -rf -- "${work_dir}"
    rm -f -- "${active_file}"
    exit 0
    ;;
  boot)
    [[ $# -eq 4 && "$4" =~ ^[0-9a-f]{40}$ ]] || exit 64
    if [[ -e "${active_file}" ]]; then
      echo 'An integration run is already active' >&2
      exit 1
    fi
    ;;
  *) echo "expected boot, assert or teardown" >&2; exit 64 ;;
esac

# Archive only the commit approved by the operator. The runner supplies no
# executable files or paths. Archive by SHA so checkout changes cannot race it.
IFS= read -r approved_checkout < "${CI_ROOT}/approved-checkout"
approved_revision="$(git -C "${approved_checkout}" rev-parse HEAD)"
if [[ "$4" != "${approved_revision}" ]]; then
  echo "CI revision must match HEAD in the host's approved checkout" >&2
  exit 1
fi

# LXC creation metadata first became available in Proxmox VE 9.3.
version="$(pveversion)"
if [[ ! "${version}" =~ ^pve-manager/([1-9][0-9]*)\.([0-9]+)\. ]] ||
   (( BASH_REMATCH[1] < 9 || (BASH_REMATCH[1] == 9 && BASH_REMATCH[2] < 3) )); then
  echo 'CI requires Proxmox VE 9.3 or later for LXC creation records' >&2
  exit 1
fi

work_dir="${CI_ROOT}/${marker}"
mkdir -- "${work_dir}"

# Publish the active run under the host lock before starting any guest.
active_tmp="$(mktemp "${CI_ROOT}/.active-run.XXXXXX")"
trap 'rm -f -- "${active_tmp}"' EXIT
printf '%s\n' "${marker}" > "${active_tmp}"
mv -fT -- "${active_tmp}" "${active_file}"

mkdir -- "${work_dir}/checkout"
git -C "${approved_checkout}" archive "${approved_revision}" | tar -x -C "${work_dir}/checkout"
cd "${work_dir}/checkout"

# The run directory is private. Keep the installer's usual file creation modes.
umask 0022
result="${work_dir}/result.json"
components="${target}"
# Full-stack assertions cover the optional MCP component as well.
if [[ "${target}" == all ]]; then
  components=wazuh,thehive-cortex,misp,zeek-suricata,dashboards,mcp
fi
bash scripts/install.sh --components "${components}" --preset minimal \
  --bridge vmbr0 --storage local-lvm --ip-mode dhcp --non-interactive \
  --vmid-start 9000 --ci-run-tag "${marker}" --state-dir "${work_dir}" \
  --json-out "${result}" --mcp-config-out "${work_dir}/mcp-clients.json" \
  --navigator-out "${work_dir}/navigator.json" --log-file "${work_dir}/install.log"

: > "${work_dir}/boot-complete"
