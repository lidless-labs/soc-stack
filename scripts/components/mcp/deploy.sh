#!/usr/bin/env bash
# scripts/components/mcp/deploy.sh
# Runs INSIDE the mcp LXC. Idempotent. Installs 7 MCP servers by default (9 with opt-in) as systemd services.
# NODE_MAJOR_VERSION defaults to 22; the orchestrator supplies the shared value.

set -euo pipefail
: "${NODE_MAJOR_VERSION:=22}"
: "${SOC_STATE_DIR:?}"; : "${SOC_COMPONENT:=mcp}"
: "${SOC_MCP_BIND_HOST:=127.0.0.1}"
STATE_FILE="${SOC_STATE_DIR}/state/${SOC_COMPONENT}.json"
SECRETS_DIR="${SOC_STATE_DIR}/secrets"
INSTALL_DIR="/opt/soc-mcp"
mkdir -p "${SOC_STATE_DIR}/state" "${SECRETS_DIR}" "${INSTALL_DIR}"
chmod 700 "${SECRETS_DIR}" 2>/dev/null || true

log() { printf '[mcp-deploy] %s\n' "$*"; }
write_failed() {
  jq -n --arg err "$1" '{component:"mcp",status:"failed",error:$err}' > "${STATE_FILE}"
  log "FAILED: $1"; exit 1
}
trap 'write_failed "aborted on line $LINENO"' ERR

# shellcheck source=scripts/components/mcp/servers.lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/servers.lib.sh"
mcp_select_servers "${SOC_MCP_EXTRA_SERVERS:-0}"
if [[ "${SOC_MCP_EXTRA_SERVERS:-0}" == 1 ]]; then
  log "WARNING: rapid7 and sophos upstream repositories are archived; opting in to unsupported integrations"
else
  log "skipping rapid7 and sophos (archived upstream); set SOC_MCP_EXTRA_SERVERS=1 to opt in"
fi

# Retiring the opt-in selection must also close previously deployed endpoints.
# Only manage the two owned optional units; preserve their files for later opt-in.
for name in "${MCP_OPTIONAL_SERVERS[@]}"; do
  if ! mcp_server_selected "${name}"; then
    if systemctl is-enabled --quiet "soc-mcp-${name}.service" 2>/dev/null \
      || systemctl is-active --quiet "soc-mcp-${name}.service" 2>/dev/null; then
      log "stopping and disabling unselected soc-mcp-${name}.service"
      systemctl disable --now "soc-mcp-${name}.service"
    fi
  fi
done

# Idempotency: every systemd unit active?
all_active=1
for name in "${MCP_SERVERS[@]}"; do
  if ! systemctl is-active --quiet "soc-mcp-${name}" 2>/dev/null; then
    all_active=0; break
  fi
done

export DEBIAN_FRONTEND=noninteractive

# Retire NodeSource's legacy one-line/deb822 entries and old signing-key path.
rm -f /etc/apt/sources.list.d/nodesource.list \
  /etc/apt/sources.list.d/nodesource.sources \
  /usr/share/keyrings/nodesource.gpg \
  /etc/apt/keyrings/nodesource.gpg

nodejs_needs_install() {
  if ! command -v node >/dev/null 2>&1; then
    return 0
  fi
  local installed_major
  installed_major="$(node -v | sed 's/[v.]/ /g' | awk '{print $1}')"
  (( installed_major < NODE_MAJOR_VERSION ))
}

# Active proxy units can survive a server exiting, so also check Node on reruns.
if [[ "${all_active}" -eq 0 ]] || nodejs_needs_install; then
  log "installing deps"
  apt-get update -qq
  apt-get install -y -qq curl git ca-certificates gnupg jq openssl python3-pip python3-venv

  # Wait for DNS + connectivity (LXC may not be fully online yet)
  for _ in $(seq 1 30); do
    if curl -sf --max-time 3 https://github.com/ >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if nodejs_needs_install; then
    log "installing Node.js ${NODE_MAJOR_VERSION}"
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

  # Install mcp-proxy: bridges stdio MCP servers to SSE endpoints.
  # The MCP server repos use stdio transport (the primary MCP transport,
  # what Claude Desktop uses directly). mcp-proxy wraps each as an SSE endpoint
  # so remote MCP clients can connect over HTTP.
  if [[ ! -x /usr/local/bin/mcp-proxy ]]; then
    log "installing mcp-proxy (stdio <-> SSE bridge) into /opt/mcp-proxy venv"
    python3 -m venv /opt/mcp-proxy
    /opt/mcp-proxy/bin/pip install --quiet --upgrade pip
    /opt/mcp-proxy/bin/pip install --quiet mcp-proxy
    ln -sf /opt/mcp-proxy/bin/mcp-proxy /usr/local/bin/mcp-proxy
  fi
fi

IP="$(hostname -I | awk '{print $1}')"
ENDPOINT_HOST="${SOC_MCP_BIND_HOST}"
if [[ "${ENDPOINT_HOST}" == "0.0.0.0" || "${ENDPOINT_HOST}" == "::" ]]; then
  ENDPOINT_HOST="${IP}"
fi
ENDPOINTS_JSON='[]'

for name in "${MCP_SERVERS[@]}"; do
  IFS='|' read -r repo ref port env_keys entry_point <<< "${SERVERS[$name]}"
  dest="${INSTALL_DIR}/${name}-mcp"

  # Token: persisted on first install, reused on idempotent re-runs
  token_file="${SECRETS_DIR}/mcp-${name}-token.txt"
  if [[ -f "${token_file}" ]]; then
    token="$(cat "${token_file}")"
  else
    token="$(openssl rand -hex 20)"
    printf '%s' "${token}" > "${token_file}"
    chmod 600 "${token_file}"
  fi

  # Clone or update repo, then check out the pinned ref
  if [[ -d "${dest}/.git" ]]; then
    git -C "${dest}" remote set-url origin "${repo}"
    git -C "${dest}" fetch --quiet origin || true
  else
    # Retry git clone up to 3 times
    clone_ok=0
    for attempt in 1 2 3; do
      if git clone --quiet "${repo}" "${dest}"; then
        clone_ok=1; break
      fi
      log "clone attempt ${attempt}/3 failed for ${repo}, retrying in 5s"
      sleep 5
      rm -rf "${dest}"
    done
    [[ "${clone_ok}" -eq 1 ]] || write_failed "git clone failed for ${repo} after 3 attempts"
  fi
  git -C "${dest}" checkout --quiet --detach "${ref}" \
    || write_failed "pinned ref ${ref} not found in ${repo}"
  ( cd "${dest}" && npm install --silent && (npm run build --silent 2>/dev/null || true) )

  # systemd unit + env file
  env_file="/etc/soc-mcp/${name}.env"
  mkdir -p /etc/soc-mcp
  if [[ ! -f "${env_file}" ]]; then
    {
      echo "# Populated by integrate.sh after peer components come up."
      echo "PORT=${port}"
      echo "MCP_BEARER_TOKEN=${token}"
      echo "MCP_TRANSPORT=sse"
      # placeholders for the per-server env keys
      IFS=',' read -r -a keys <<< "${env_keys}"
      for k in "${keys[@]}"; do
        echo "${k}="
      done
    } > "${env_file}"
    chmod 600 "${env_file}"
  fi

  unit="/etc/systemd/system/soc-mcp-${name}.service"
  cat > "${unit}" <<UEOF
[Unit]
Description=SOC MCP server: ${name} (stdio wrapped as SSE via mcp-proxy)
After=network.target

[Service]
Type=simple
EnvironmentFile=${env_file}
WorkingDirectory=${dest}
ExecStart=/usr/local/bin/mcp-proxy --sse-port \${PORT} --sse-host ${SOC_MCP_BIND_HOST} -- /usr/bin/node ${entry_point}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
UEOF

  systemctl daemon-reload
  systemctl enable "soc-mcp-${name}.service" >/dev/null 2>&1 || true
  # Restart so a rerun picks up a new Node, entry point or checkout.
  systemctl restart "soc-mcp-${name}.service" >/dev/null 2>&1 || true

  ENDPOINTS_JSON="$(jq --arg n "${name}" --arg url "http://${ENDPOINT_HOST}:${port}/sse" --arg tok "${token}" \
    '. + [{name:$n, url:$url, token:$tok}]' <<< "${ENDPOINTS_JSON}")"
done

jq -n \
  --arg ip "${IP}" \
  --arg bind_host "${SOC_MCP_BIND_HOST}" \
  --argjson eps "${ENDPOINTS_JSON}" \
  '{
    component: "mcp",
    status: "deployed",
    host_ip: $ip,
    bind_host: $bind_host,
    mcp_endpoints: $eps,
    services: ($eps | map("soc-mcp-" + .name))
  }' > "${STATE_FILE}"

log "deployed ${#MCP_SERVERS[@]} MCP servers"
trap - ERR
