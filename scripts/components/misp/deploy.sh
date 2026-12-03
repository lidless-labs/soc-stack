#!/usr/bin/env bash
# scripts/components/misp/deploy.sh
# Runs INSIDE the misp LXC. Idempotent. Deploys the Docker Compose stack and
# rotates the admin password + generates an API key via the cake CLI.
#
# Required env (set by orchestrator):
#   SOC_STATE_DIR        - local-to-LXC dir; orchestrator pulls it back via pct pull
#   SOC_COMPONENT        - "misp"
#   SOC_PRESET           - informational
#   SOC_NON_INTERACTIVE  - "1"
#
# Result JSON keys (written to ${SOC_STATE_DIR}/state/misp.json on success):
#   component, status, url, api_url, admin_user, admin_password, api_key, services

set -euo pipefail

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"
: "${SOC_COMPONENT:=misp}"

STATE_FILE="${SOC_STATE_DIR}/state/${SOC_COMPONENT}.json"
SECRETS_DIR="${SOC_STATE_DIR}/secrets"
STACK_DIR="/opt/soc-stack/misp"
mkdir -p "${SOC_STATE_DIR}/state" "${SECRETS_DIR}" "${STACK_DIR}"
chmod 700 "${SECRETS_DIR}" 2>/dev/null || true

MISP_ADMIN_EMAIL="admin@admin.test"

log() { printf '[misp-deploy] %s\n' "$*"; }

get_or_create_secret() {
  local name="$1"
  local file="${SECRETS_DIR}/${name}.txt"
  if [[ -f "${file}" ]]; then
    cat "${file}"
    return 0
  fi
  local value
  value="$(openssl rand -hex 24)"
  printf '%s' "${value}" > "${file}"
  chmod 600 "${file}"
  printf '%s' "${value}"
}

write_failed() {
  local err="$1"
  jq -n --arg err "${err}" '{
    component: "misp",
    status: "failed",
    error: $err
  }' > "${STATE_FILE}"
  log "FAILED: ${err}"
  exit 1
}
trap 'write_failed "deploy.sh aborted on line $LINENO"' ERR

write_deployed_state() {
  # Match the trailing newline handling of Bash command substitution on reruns.
  jq -n \
    --arg ip "$1" \
    --arg email "${MISP_ADMIN_EMAIL}" \
    --rawfile pw "${SECRETS_DIR}/misp-admin.txt" \
    --rawfile key "${SECRETS_DIR}/misp-apikey.txt" \
    '{
      component: "misp",
      status: "deployed",
      url: ("https://" + $ip),
      api_url: ("https://" + $ip),
      admin_user: $email,
      admin_password: ($pw | sub("\n+$"; "")),
      api_key: ($key | sub("\n+$"; "")),
      services: ["mariadb","redis","misp-core","misp-modules"]
    }' > "${STATE_FILE}" || write_failed "could not write deployed MISP state"
}

# --- Idempotency: already running and healthy? ---
if docker compose -f "${STACK_DIR}/docker-compose.yml" ps 2>/dev/null | grep -q "misp-core.*running"; then
  log "stack already running, refreshing state"
  IP="$(hostname -I | awk '{print $1}')"

  MISP_PASS="$(cat "${SECRETS_DIR}/misp-admin.txt" 2>/dev/null || echo "")"
  MISP_KEY="$(cat "${SECRETS_DIR}/misp-apikey.txt" 2>/dev/null || echo "")"

  # Never report deployed with missing credentials: a previous run that died
  # mid-rotation would otherwise look healthy while nothing can authenticate.
  if [[ -z "${MISP_PASS}" || -z "${MISP_KEY}" ]]; then
    write_failed "stack is running but stored credentials are incomplete under ${SECRETS_DIR}; run destroy.sh for misp, then redeploy"
  fi

  write_deployed_state "${IP}"
  exit 0
fi

# --- Fresh install ---
export DEBIAN_FRONTEND=noninteractive

log "installing docker engine + compose"
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg jq
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
# shellcheck disable=SC1091
. /etc/os-release
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

log "writing docker-compose.yml"
# CRITICAL gotcha (docs/gotchas.md): default InnoDB buffer pool is 2GB, causes
# OOM on 4GB hosts. Hardcode 512M; sufficient for standard preset (4GB RAM).
MISP_DB_PASS="$(get_or_create_secret misp-db)"
MISP_DB_ROOT_PASS="$(get_or_create_secret misp-db-root)"
cat > "${STACK_DIR}/docker-compose.yml" <<COMPOSE_EOF
services:
  misp-core:
    # Verified 2026-11-28 from the official registry; see docs/operations/artifact-pins.md.
    image: ghcr.io/misp/misp-docker/misp-core:v2.4.198@sha256:9d1208e64756f1ef2e2f64c9d746fd64e9d715f838fccbb4dab9b8043b85e64e
    hostname: misp
    restart: unless-stopped
    ports:
      - "443:443"
      - "80:80"
    environment:
      MISP_ADMIN_EMAIL: "admin@admin.test"
      MISP_ADMIN_PASSPHRASE: "admin"
      MISP_BASEURL: "https://localhost"
      MYSQL_PASSWORD: "${MISP_DB_PASS}"
    volumes:
      - misp-data:/var/www/MISP
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_started
    healthcheck:
      test: ["CMD-SHELL", "curl -sfk https://localhost/users/login || exit 1"]
      interval: 30s
      timeout: 10s
      retries: 10
      start_period: 120s

  db:
    # Verified 2026-11-28 from the official registry; see docs/operations/artifact-pins.md.
    image: mariadb:10.11@sha256:aed943ea1f5904cc600bc1459fb25fe09b1a4cf76b6c1ef9a65af57a8b9f1738
    hostname: db
    restart: unless-stopped
    environment:
      MYSQL_DATABASE: misp
      MYSQL_USER: misp
      MYSQL_PASSWORD: "${MISP_DB_PASS}"
      MYSQL_ROOT_PASSWORD: "${MISP_DB_ROOT_PASS}"
      INNODB_BUFFER_POOL_SIZE: "512M"
    volumes:
      - misp-db-data:/var/lib/mysql
    command: >
      --innodb-buffer-pool-size=512M
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 30s

  redis:
    # Verified 2026-11-28 from the official registry; see docs/operations/artifact-pins.md.
    image: redis:7-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
    hostname: redis
    restart: unless-stopped

  misp-modules:
    # Verified 2026-11-28 from the official registry; see docs/operations/artifact-pins.md.
    image: ghcr.io/misp/misp-docker/misp-modules:v2.4.198@sha256:f346f82217db9aa40ac384352e98d21fb624a6c31412fa14b0cbf18630316d10
    restart: unless-stopped
    depends_on:
      - misp-core

volumes:
  misp-data:
  misp-db-data:
COMPOSE_EOF

log "starting compose stack (MISP takes 2-4 minutes to initialize)"
docker compose -f "${STACK_DIR}/docker-compose.yml" up -d

wait_http() {
  local url="$1"
  local timeout="${2:-180}"
  local elapsed=0
  while (( elapsed < timeout )); do
    # shellcheck disable=SC2166
    if curl -sk -o /dev/null --max-time 5 "${url}"; then return 0; fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  return 1
}

log "waiting for MISP heartbeat (up to 900s, MISP first-run is slow)"
elapsed=0
while (( elapsed < 900 )); do
  if curl -sfk --max-time 5 -o /dev/null "https://localhost/users/heartbeat"; then
    log "MISP heartbeat OK after ${elapsed}s"
    break
  fi
  sleep 10
  elapsed=$((elapsed + 10))
  (( elapsed % 60 == 0 )) && log "  ... ${elapsed}s, still waiting"
done
if (( elapsed >= 900 )); then
  write_failed "MISP did not become healthy within 900s"
fi

# --- Generate API key via cake CLI ---
# MISP advanced authkeys are enabled by default; the REST endpoint approach is
# unreliable at first boot. The cake CLI is the authoritative method.
# (docs/gotchas.md: Advanced Authkeys section)
log "generating API key via cake CLI (retries up to 180s for DB init)"
MISP_API_KEY=""
cake_elapsed=0
while [[ -z "${MISP_API_KEY}" ]] && (( cake_elapsed < 180 )); do
  MISP_API_KEY="$(docker compose -f "${STACK_DIR}/docker-compose.yml" exec -T misp-core bash -c \
    "/var/www/MISP/app/Console/cake user change_authkey ${MISP_ADMIN_EMAIL}" 2>/dev/null \
    | grep -oP '[a-zA-Z0-9]{40}' | head -1 || true)"
  if [[ -z "${MISP_API_KEY}" ]]; then
    log "  cake CLI not ready yet (${cake_elapsed}s), retrying in 15s"
    sleep 15
    cake_elapsed=$((cake_elapsed + 15))
  fi
done

if [[ -z "${MISP_API_KEY}" ]]; then
  write_failed "could not generate API key via cake CLI after ${cake_elapsed}s"
fi
log "API key obtained (${#MISP_API_KEY} chars)"

# --- Admin password rotation ---
# POST /users/edit/1 with JSON body, Authorization: <api_key> header.
# Persisted before rotation so a crash mid-rotation is recoverable on re-run.
MISP_ADMIN_PASS="$(get_or_create_secret misp-admin)"
auth_dir="$(mktemp -d)"
trap 'rm -rf -- "${auth_dir}"' EXIT
auth_header="${auth_dir}/authorization"
(umask 0077; printf 'Authorization: %s\n' "${MISP_API_KEY}" > "${auth_header}")

log "rotating admin password"
printf '%s' "${MISP_ADMIN_PASS}" | jq -Rs '{password: ., confirm_password: .}' \
  | curl -skf -X POST "https://localhost/users/edit/1" \
      -H "@${auth_header}" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json" \
      --data @- \
      -o /dev/null \
  || write_failed "MISP admin password rotation request failed (default passphrase may still be active)"

# Verify the API key actually authenticates before reporting deployed.
curl -skf "https://localhost/users/view/me" \
  -H "@${auth_header}" \
  -H "Accept: application/json" \
  -o /dev/null \
  || write_failed "MISP API key verification failed after rotation"

rm -rf -- "${auth_dir}"
trap - EXIT

# --- Persist secrets ---
printf '%s' "${MISP_ADMIN_PASS}" > "${SECRETS_DIR}/misp-admin.txt"
printf '%s' "${MISP_API_KEY}"    > "${SECRETS_DIR}/misp-apikey.txt"
chmod 600 "${SECRETS_DIR}/misp-admin.txt" "${SECRETS_DIR}/misp-apikey.txt"

IP="$(hostname -I | awk '{print $1}')"

write_deployed_state "${IP}"

log "deploy complete: MISP at https://${IP}"
trap - ERR
