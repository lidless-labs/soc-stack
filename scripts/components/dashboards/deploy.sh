#!/usr/bin/env bash
# scripts/components/dashboards/deploy.sh
# Runs INSIDE the dashboards LXC. Idempotent. Installs Bro Hunter + Playbook Forge
# with nginx reverse proxy.
#
# Required env (set by orchestrator via pct exec):
#   SOC_STATE_DIR        - path inside the LXC (e.g. /var/lib/soc-stack)
#   SOC_COMPONENT        - "dashboards"
#   SOC_PRESET           - informational
#   SOC_NON_INTERACTIVE  - "1"
#   NODE_MAJOR_VERSION   - Node.js major version (default 22)
#
# On success: writes ${SOC_STATE_DIR}/state/dashboards.json with status=deployed
# On failure: writes ${SOC_STATE_DIR}/state/dashboards.json with status=failed + error

set -euo pipefail
: "${NODE_MAJOR_VERSION:=22}"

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

# Repo + path constants
BROHUNTER_REPO="https://github.com/solomonneas/bro-hunter.git"
PLAYBOOKFORGE_REPO="https://github.com/solomonneas/playbook-forge.git"
INSTALL_DIR="/opt/s3-dashboards"
BROHUNTER_DIR="${INSTALL_DIR}/bro-hunter"
PLAYBOOKFORGE_DIR="${INSTALL_DIR}/playbook-forge"
BROHUNTER_PORT=5174
PLAYBOOKFORGE_PORT=5177

# Idempotency: both services active AND nginx active?
if systemctl is-active --quiet s3-bro-hunter 2>/dev/null \
   && systemctl is-active --quiet s3-playbook-forge 2>/dev/null \
   && systemctl is-active --quiet nginx 2>/dev/null; then
  log "all services already running, refreshing state"
  IP="$(hostname -I | awk '{print $1}')"
  jq -n \
    --arg ip "${IP}" \
    --argjson bh_port "${BROHUNTER_PORT}" \
    --argjson pf_port "${PLAYBOOKFORGE_PORT}" \
    '{
      component: "dashboards",
      status: "deployed",
      host_ip: $ip,
      bro_hunter_url: ("http://" + $ip + "/bro-hunter/"),
      playbook_forge_url: ("http://" + $ip + "/playbook-forge/"),
      services: ["nginx","s3-bro-hunter","s3-playbook-forge"]
    }' > "${STATE_FILE}"
  trap - ERR
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
# Retire NodeSource's legacy one-line/deb822 entries and old signing-key path.
rm -f /etc/apt/sources.list.d/nodesource.list \
  /etc/apt/sources.list.d/nodesource.sources \
  /usr/share/keyrings/nodesource.gpg \
  /etc/apt/keyrings/nodesource.gpg
log "updating apt"
apt-get update -qq
apt-get install -y -qq nginx git python3-venv curl ca-certificates gnupg jq

nodejs_needs_install() {
  if ! command -v node >/dev/null 2>&1; then
    return 0
  fi
  local installed_major
  installed_major="$(node -v | cut -d. -f1 | tr -d v)"
  (( installed_major < NODE_MAJOR_VERSION ))
}

# Install the shared Node.js LTS from NodeSource if missing or too old
if nodejs_needs_install; then
  log "installing Node.js ${NODE_MAJOR_VERSION} from NodeSource"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o /tmp/nodesource-repo.gpg.key
  gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg /tmp/nodesource-repo.gpg.key
  chmod a+r /etc/apt/keyrings/nodesource.gpg
  rm -f /tmp/nodesource-repo.gpg.key
  cat > /etc/apt/sources.list.d/nodesource.sources <<EOF
Types: deb
URIs: https://deb.nodesource.com/node_${NODE_MAJOR_VERSION}.x
Suites: nodistro
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/nodesource.gpg
EOF
  apt-get update -qq
  apt-get install -y -qq nodejs
fi
log "node $(node -v), npm $(npm -v)"

mkdir -p "${INSTALL_DIR}"

# Clone or update Bro Hunter
if [[ -d "${BROHUNTER_DIR}/.git" ]]; then
  log "updating Bro Hunter"
  git -C "${BROHUNTER_DIR}" pull --quiet
else
  log "cloning Bro Hunter"
  git clone --quiet "${BROHUNTER_REPO}" "${BROHUNTER_DIR}"
fi
# Both repos keep their Vite app in web/ (root package.json lacks tsconfig)
log "building Bro Hunter (web/ subdir)"
cd "${BROHUNTER_DIR}/web"
npm install --silent
# Skip tsc typecheck (upstream has unused-var errors); run vite directly
npx --yes vite build --outDir dist

# Clone or update Playbook Forge
if [[ -d "${PLAYBOOKFORGE_DIR}/.git" ]]; then
  log "updating Playbook Forge"
  git -C "${PLAYBOOKFORGE_DIR}" pull --quiet
else
  log "cloning Playbook Forge"
  git clone --quiet "${PLAYBOOKFORGE_REPO}" "${PLAYBOOKFORGE_DIR}"
fi
log "building Playbook Forge (web/ subdir)"
cd "${PLAYBOOKFORGE_DIR}/web"
npm install --silent
npx --yes vite build --outDir dist

# Systemd unit: Bro Hunter (vite preview from web/ subdir)
cat > /etc/systemd/system/s3-bro-hunter.service <<EOF
[Unit]
Description=S3 Stack - Bro Hunter
After=network.target

[Service]
Type=simple
WorkingDirectory=${BROHUNTER_DIR}/web
ExecStart=npx vite preview --port ${BROHUNTER_PORT} --host 127.0.0.1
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

# Systemd unit: Playbook Forge (vite preview from web/ subdir)
cat > /etc/systemd/system/s3-playbook-forge.service <<EOF
[Unit]
Description=S3 Stack - Playbook Forge
After=network.target

[Service]
Type=simple
WorkingDirectory=${PLAYBOOKFORGE_DIR}/web
ExecStart=npx vite preview --port ${PLAYBOOKFORGE_PORT} --host 127.0.0.1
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
systemctl enable --now s3-bro-hunter
systemctl enable --now s3-playbook-forge
log "systemd services enabled and started"

# Nginx reverse proxy config
cat > /etc/nginx/sites-available/s3-dashboards <<'NGINXEOF'
# S3 Stack - Custom Dashboards
# Bro Hunter:     /bro-hunter/
# Playbook Forge: /playbook-forge/

server {
    listen 80 default_server;
    server_name _;

    location /bro-hunter/ {
        proxy_pass http://127.0.0.1:5174/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /playbook-forge/ {
        proxy_pass http://127.0.0.1:5177/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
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
nginx -t && systemctl reload nginx
log "nginx configured"

# Zeek log mount point (populated by integrate.sh bind-mount from Proxmox host)
mkdir -p "${INSTALL_DIR}/zeek-logs"

IP="$(hostname -I | awk '{print $1}')"

jq -n \
  --arg ip "${IP}" \
  '{
    component: "dashboards",
    status: "deployed",
    host_ip: $ip,
    bro_hunter_url: ("http://" + $ip + "/bro-hunter/"),
    playbook_forge_url: ("http://" + $ip + "/playbook-forge/"),
    services: ["nginx","s3-bro-hunter","s3-playbook-forge"]
  }' > "${STATE_FILE}"

log "dashboards deploy complete"
trap - ERR
