#!/usr/bin/env bash
# scripts/components/dashboards/deploy.sh
# Runs INSIDE the dashboards LXC. Idempotent. Installs Vervet + Hotwash
# with nginx reverse proxy.
#
# Required env (set by orchestrator via pct exec):
#   SOC_STATE_DIR        - path inside the LXC (e.g. /var/lib/soc-stack)
#   SOC_COMPONENT        - "dashboards"
#   SOC_PRESET           - informational
#   SOC_NON_INTERACTIVE  - "1"
#   NODE_MAJOR_VERSION   - Node.js major version from scripts/lib/nodejs.sh
#
# On success: writes ${SOC_STATE_DIR}/state/dashboards.json with status=deployed
# On failure: writes ${SOC_STATE_DIR}/state/dashboards.json with status=failed + error

set -euo pipefail
: "${NODE_MAJOR_VERSION:?NODE_MAJOR_VERSION must be supplied by the orchestrator}"

: "${SOC_STATE_DIR:?SOC_STATE_DIR must be set}"
: "${SOC_COMPONENT:=dashboards}"

STATE_FILE="${SOC_STATE_DIR}/state/${SOC_COMPONENT}.json"
SECRETS_DIR="${SOC_STATE_DIR}/secrets"
mkdir -p "${SOC_STATE_DIR}/state" "${SECRETS_DIR}"

log() { printf '[dash-deploy] %s\n' "$*"; }

write_failed() {
  local err="$1"
  jq -n --arg err "${err}" '{component:"dashboards",status:"failed",error:$err}' > "${STATE_FILE}"
  log "FAILED: ${err}"
  exit 1
}

trap 'write_failed "aborted on line $LINENO"' ERR

nodejs_needs_install() {
  if ! command -v node >/dev/null 2>&1; then
    return 0
  fi
  local installed_major
  installed_major="$(node -v | cut -d. -f1 | tr -d v)"
  (( installed_major < NODE_MAJOR_VERSION ))
}

# shellcheck disable=SC2120 # tests pass a fake apt root; production calls use the real root.
cleanup_nodesource_config() {
  local apt_root="${1:-}"
  rm -f "${apt_root}/etc/apt/sources.list.d/nodesource.list" \
    "${apt_root}/usr/share/keyrings/nodesource.gpg"
  if nodejs_needs_install; then
    rm -f "${apt_root}/etc/apt/sources.list.d/nodesource.sources" \
      "${apt_root}/etc/apt/keyrings/nodesource.gpg"
  fi
}

# shellcheck disable=SC2120 # tests pass a fake apt root; production calls use the real root.
install_nodejs_from_nodesource() {
  local apt_root="${1:-}"
  local keyring_dir="${apt_root}/etc/apt/keyrings"
  local sources_dir="${apt_root}/etc/apt/sources.list.d"
  rm -f "${sources_dir}/nodesource.sources" "${keyring_dir}/nodesource.gpg"
  install -m 0755 -d "${keyring_dir}" "${sources_dir}"
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | (umask 0077; gpg --dearmor --yes -o "${keyring_dir}/nodesource.gpg")
  chmod 0644 "${keyring_dir}/nodesource.gpg"
  cat > "${sources_dir}/nodesource.sources" <<EOF
Types: deb
URIs: https://deb.nodesource.com/node_${NODE_MAJOR_VERSION}.x
Suites: nodistro
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: ${keyring_dir}/nodesource.gpg
EOF
  apt-get update -qq
  apt-get install -y -qq nodejs
}

# Latest GitHub releases when pinned. Fetch the commit IDs, not the tags.
VERVET_REPO="https://github.com/lidless-labs/vervet.git"
VERVET_REF="924779ee369cdc3920dc89674552bf39d0814e2e" # v0.1.1
HOTWASH_REPO="https://github.com/lidless-labs/hotwash.git"
HOTWASH_REF="d008c0671798c4ee32f2630e23c2d042b66ea6eb" # v0.2.2

INSTALL_DIR="/opt/s3-dashboards"
VERVET_DIR="${INSTALL_DIR}/vervet"
HOTWASH_DIR="${INSTALL_DIR}/hotwash"
VERVET_PORT=5174
HOTWASH_PORT=5177

at_pinned_commit() {
  local dir="$1" ref="$2" head
  head="$(git -C "${dir}" rev-parse --verify HEAD 2>/dev/null)" && [[ "${head}" == "${ref}" ]]
}

checkout_dashboard() {
  local name="$1" dir="$2" repo="$3" ref="$4"
  log "checking out ${name}"
  mkdir -p "${dir}"
  if [[ ! -d "${dir}/.git" ]]; then
    git -C "${dir}" init --quiet || write_failed "could not initialize ${name} source tree"
  fi
  git -C "${dir}" fetch --quiet --depth=1 "${repo}" "${ref}" \
    || write_failed "could not fetch the pinned ${name} commit"
  git -C "${dir}" checkout --quiet --detach --force FETCH_HEAD \
    || write_failed "could not check out the pinned ${name} commit"
  if ! at_pinned_commit "${dir}" "${ref}"; then
    write_failed "${name} checkout does not match its pinned commit"
  fi
}

write_deployed() {
  local ip
  ip="$(hostname -I | awk '{print $1}')"
  jq -n --arg ip "${ip}" --arg vervet "${VERVET_REF}" --arg hotwash "${HOTWASH_REF}" \
    '{
      component: "dashboards",
      status: "deployed",
      host_ip: $ip,
      vervet_url: ("http://" + $ip + "/vervet/"),
      hotwash_url: ("http://" + $ip + "/hotwash/"),
      revisions: {vervet: $vervet, hotwash: $hotwash},
      services: ["nginx","s3-vervet","s3-hotwash"]
    }' > "${STATE_FILE}"
}

# A running service alone does not prove its build used the current pin.
if [[ -f "${STATE_FILE}" ]] \
   && jq -e --arg vervet "${VERVET_REF}" --arg hotwash "${HOTWASH_REF}" \
        '.status == "deployed" and .revisions == {vervet: $vervet, hotwash: $hotwash}' \
        "${STATE_FILE}" >/dev/null \
   && at_pinned_commit "${VERVET_DIR}" "${VERVET_REF}" \
   && at_pinned_commit "${HOTWASH_DIR}" "${HOTWASH_REF}" \
   && systemctl is-active --quiet s3-vervet 2>/dev/null \
   && systemctl is-active --quiet s3-hotwash 2>/dev/null \
   && systemctl is-active --quiet nginx 2>/dev/null; then
  log "all services already running at pinned commits, refreshing state"
  write_deployed
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
cleanup_nodesource_config
log "updating apt"
apt-get update -qq
apt-get install -y -qq nginx git python3-venv curl ca-certificates gnupg jq

# Install the shared Node.js LTS from NodeSource if missing or too old
if nodejs_needs_install; then
  log "installing Node.js ${NODE_MAJOR_VERSION} from NodeSource"
  install_nodejs_from_nodesource
fi
log "node $(node -v), npm $(npm -v)"

# Verify both source trees before executing any upstream build scripts.
checkout_dashboard Vervet "${VERVET_DIR}" "${VERVET_REPO}" "${VERVET_REF}"
checkout_dashboard Hotwash "${HOTWASH_DIR}" "${HOTWASH_REPO}" "${HOTWASH_REF}"

log "building Vervet from the repository root"
cd "${VERVET_DIR}"
# Vite prefixes the assets. React Router also needs that base for client routes.
grep -q '^    <BrowserRouter>$' web/src/App.tsx
sed -i 's/<BrowserRouter>/<BrowserRouter basename={import.meta.env.BASE_URL}>/' web/src/App.tsx
npm ci --no-audit --no-fund
npm run build -- --base /vervet/

log "building Hotwash from web/"
cd "${HOTWASH_DIR}/web"
npm ci --no-audit --no-fund
npm run build -- --base /hotwash/

# Vervet resolves Vite and its config from the repository root.
cat > /etc/systemd/system/s3-vervet.service <<EOF
[Unit]
Description=S3 Stack - Vervet
After=network.target

[Service]
Type=simple
WorkingDirectory=${VERVET_DIR}
ExecStart=npm run preview -- --base /vervet/ --port ${VERVET_PORT} --host 127.0.0.1 --strictPort
Restart=on-failure
RestartSec=5
Environment=NODE_ENV=production
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
EOF

# Systemd unit: Hotwash (vite preview from web/ subdir)
cat > /etc/systemd/system/s3-hotwash.service <<EOF
[Unit]
Description=S3 Stack - Hotwash
After=network.target

[Service]
Type=simple
WorkingDirectory=${HOTWASH_DIR}/web
ExecStart=npm run preview -- --base /hotwash/ --port ${HOTWASH_PORT} --host 127.0.0.1 --strictPort
Restart=on-failure
RestartSec=5
Environment=NODE_ENV=production
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable s3-vervet s3-hotwash
systemctl restart s3-vervet s3-hotwash
log "systemd services enabled and started"

# Nginx reverse proxy config
cat > /etc/nginx/sites-available/s3-dashboards <<'NGINXEOF'
# S3 Stack - Custom Dashboards
# Vervet:  /vervet/
# Hotwash: /hotwash/

server {
    listen 80 default_server;
    server_name _;

    location /vervet/ {
        proxy_pass http://127.0.0.1:5174;
        proxy_http_version 1.1;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /hotwash/ {
        proxy_pass http://127.0.0.1:5177;
        proxy_http_version 1.1;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location / {
        return 200 'S3 Stack Dashboards\n';
        add_header Content-Type text/plain;
    }
}
NGINXEOF

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/s3-dashboards /etc/nginx/sites-enabled/s3-dashboards
nginx -t
systemctl reload nginx
log "nginx configured"

# Zeek log mount point (populated by integrate.sh bind-mount from Proxmox host)
mkdir -p "${INSTALL_DIR}/zeek-logs"

write_deployed

log "dashboards deploy complete"
trap - ERR
