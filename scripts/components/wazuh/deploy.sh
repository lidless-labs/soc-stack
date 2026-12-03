#!/usr/bin/env bash
# content-guard: allow infrastructure/root-path file
# scripts/components/wazuh/deploy.sh
# Runs INSIDE the Wazuh LXC. Idempotent. Installs Wazuh single-node.
#
# Required env (set by orchestrator via pct exec):
#   SOC_STATE_DIR        - path inside the LXC (e.g. /var/lib/soc-stack);
#                          orchestrator pulls outputs via pct pull after exit
#   SOC_COMPONENT        - "wazuh"
#   SOC_PRESET           - informational
#   SOC_NON_INTERACTIVE  - "1"
#
# On success: writes ${SOC_STATE_DIR}/state/wazuh.json with status=deployed
# On failure: writes ${SOC_STATE_DIR}/state/wazuh.json with status=failed + error

set -euo pipefail

wazuh_password() {
  local account="$1" kind="$2"
  awk -F"'" -v account="${account}" -v kind="${kind}" '
    $1 ~ "^[[:blank:]]*" kind "_username:[[:blank:]]*$" && $2 == account {
      if (getline && $1 ~ "^[[:blank:]]*" kind "_password:[[:blank:]]*$") print $2
      exit
    }'
}

# The host can stream this script into a running LXC to recover an older
# install's API password without running the installer or extracting files.
if [[ "${1:-}" == --read-api-password ]]; then
  # The installer leaves its archive beside itself in root's home.
  cd /root
  tar -xOf wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt |
    wazuh_password wazuh api
  exit
fi

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"
: "${SOC_COMPONENT:=wazuh}"

# Wazuh 4.9.2 pin supplied by the operator on 2026-11-28.
# The 4.9 URL can change across patches; reject changed bytes before execution.
# Provenance: docs/operations/artifact-pins.md (not independently fetched in Cloud).
readonly WAZUH_VERSION="4.9.2"
readonly WAZUH_INSTALL_SHA256="0cf8e370cdfdd8187af16bff2bd1fd09741c02eccc00c9458b6a814c7990decc"
readonly WAZUH_INSTALL_URL="https://packages.wazuh.com/4.9/wazuh-install.sh"

STATE_FILE="${SOC_STATE_DIR}/state/${SOC_COMPONENT}.json"
SECRETS_DIR="${SOC_STATE_DIR}/secrets"
ADMIN_FILE="${SECRETS_DIR}/wazuh-admin.txt"
API_FILE="${SECRETS_DIR}/wazuh-api.txt"
mkdir -p "${SOC_STATE_DIR}/state" "${SECRETS_DIR}"
chmod 700 "${SECRETS_DIR}"
[[ ! -e "${STATE_FILE}" ]] || chmod 600 "${STATE_FILE}"

log() { printf '[wazuh-deploy] %s\n' "$*"; }

write_failed() {
  local err="$1"
  (umask 0077; jq -n --arg err "${err}" '{
    component: "wazuh",
    status: "failed",
    error: $err
  }' > "${STATE_FILE}")
  log "FAILED: ${err}"
  exit 1
}

trap 'write_failed "deploy.sh aborted on line $LINENO"' ERR

authenticated_request() {
  local auth
  auth="$(printf '%s' "$1:$2" | base64 -w0)" || return 1
  shift 2
  # Supply auth on stdin so the password and token stay out of logs and argv.
  printf 'Authorization: Basic %s\n' "${auth}" |
    curl -q --fail --silent --insecure --connect-timeout 3 --max-time 8 \
      --retry 5 --retry-connrefused --retry-max-time 30 --noproxy "*" --header @- "$@"
}

save_password() (
  umask 0077
  [[ ! -e "$1" ]] || chmod 600 "$1"
  printf '%s' "$2" > "$1"
)

# Resolve the assistant's archive beside its script on both fresh installs and retries.
cd /root
ADMIN_PASS=""
API_PASS=""
if systemctl is-active --quiet wazuh-manager 2>/dev/null \
   && systemctl is-active --quiet wazuh-indexer 2>/dev/null \
   && systemctl is-active --quiet wazuh-dashboard 2>/dev/null; then
  log "Wazuh already installed and running, refreshing state"
  [[ ! -f "${ADMIN_FILE}" ]] || ADMIN_PASS="$(cat "${ADMIN_FILE}")"
  [[ ! -f "${API_FILE}" ]] || API_PASS="$(cat "${API_FILE}")"
else
  # Wazuh-install hardware check: required on minimal preset (2GB/1c), not needed
  # on standard (4GB/2c) or production (8GB/4c) which already meet the upstream
  # 4GB/2c floor.
  WAZUH_INSTALL_FLAGS=""
  if [[ "${SOC_PRESET:-standard}" == "minimal" ]]; then
    WAZUH_INSTALL_FLAGS="-i"
    log "preset=minimal: passing -i to wazuh-install.sh to skip hardware check"
  fi

  log "Updating apt"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl wget gnupg jq

  log "Downloading Wazuh installer"
  installer_tmp="$(mktemp -d)"
  installer="${installer_tmp}/wazuh-install.sh"
  curl -fsSL "${WAZUH_INSTALL_URL}" -o "${installer}"
  if ! printf '%s  %s\n' "${WAZUH_INSTALL_SHA256}" "${installer}" | sha256sum --check --status; then
    rm -rf "${installer_tmp}"
    write_failed "Wazuh ${WAZUH_VERSION} installer SHA-256 mismatch; refusing execution"
  fi
  # The assistant resolves config.yml and its generated tar beside its script.
  # Keep that original working-directory layout after checking the private download.
  mv -- "${installer}" ./wazuh-install.sh
  rm -rf "${installer_tmp}"
  installer="./wazuh-install.sh"
  # Always write our own config.yml; the upstream URL serves a template with
  # placeholder IPs that cause wazuh-install.sh --generate-config-files to fail.
  cat > config.yml <<'EOF'
nodes:
  indexer:
    - name: node-1
      ip: "127.0.0.1"
  server:
    - name: wazuh-1
      ip: "127.0.0.1"
  dashboard:
    - name: dashboard
      ip: "127.0.0.1"
EOF

  log "Running wazuh-install.sh (this may take 10-20 minutes)"
  # shellcheck disable=SC2086
  bash "${installer}" ${WAZUH_INSTALL_FLAGS} --generate-config-files
  # shellcheck disable=SC2086
  bash "${installer}" ${WAZUH_INSTALL_FLAGS} --wazuh-indexer node-1
  # shellcheck disable=SC2086
  bash "${installer}" ${WAZUH_INSTALL_FLAGS} --start-cluster
  # shellcheck disable=SC2086
  bash "${installer}" ${WAZUH_INSTALL_FLAGS} --wazuh-server wazuh-1
  # shellcheck disable=SC2086
  bash "${installer}" ${WAZUH_INSTALL_FLAGS} --wazuh-dashboard dashboard
fi

if [[ -z "${ADMIN_PASS}" || -z "${API_PASS}" ]]; then
  # Stream just the password file. The rest of the archive never lands on disk.
  if ! passwords="$(tar -xOf wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt 2>/dev/null)"; then
    write_failed "Could not read Wazuh credentials from the install archive"
  fi
  [[ -n "${ADMIN_PASS}" ]] || ADMIN_PASS="$(wazuh_password admin indexer <<< "${passwords}")"
  [[ -n "${API_PASS}" ]] || API_PASS="$(wazuh_password wazuh api <<< "${passwords}")"
  unset passwords
fi
[[ -n "${ADMIN_PASS}" ]] || write_failed "Wazuh dashboard admin password is missing"
[[ -n "${API_PASS}" ]] || write_failed "Wazuh API administrator password is missing"

# Verify services
for svc in wazuh-manager wazuh-indexer wazuh-dashboard; do
  if ! systemctl is-active --quiet "${svc}"; then
    write_failed "${svc} did not start"
  fi
done

# The API and indexer use separate accounts. Both local services use self-signed TLS.
if ! authenticated_request wazuh "${API_PASS}" --request POST \
      https://127.0.0.1:55000/security/user/authenticate |
    jq -e '.error == 0 and ((.data.token // "") | length > 0)' >/dev/null 2>&1; then
  write_failed "Wazuh API authentication failed"
fi
if ! authenticated_request admin "${ADMIN_PASS}" https://127.0.0.1:9200/ >/dev/null; then
  write_failed "Wazuh dashboard admin authentication failed"
fi

save_password "${ADMIN_FILE}" "${ADMIN_PASS}"
save_password "${API_FILE}" "${API_PASS}"
unset ADMIN_PASS API_PASS

IP="$(hostname -I | awk '{print $1}')"

(umask 0077; jq -n \
  --arg ip "${IP}" \
  --rawfile pass "${ADMIN_FILE}" \
  --rawfile api_pass "${API_FILE}" \
  '{
    component: "wazuh",
    status: "deployed",
    url: ("https://" + $ip),
    api_url: ("https://" + $ip + ":55000"),
    agent_endpoint: ($ip + ":1515"),
    credentials: { user: "admin", password: $pass },
    api_credentials: { user: "wazuh", password: $api_pass },
    services: ["wazuh-manager","wazuh-indexer","wazuh-dashboard"]
  }' > "${STATE_FILE}")

log "Wazuh deployment complete: https://${IP}"
trap - ERR
