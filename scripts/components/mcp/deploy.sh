#!/usr/bin/env bash
# scripts/components/mcp/deploy.sh
# Runs INSIDE the mcp LXC. Idempotent. Installs 9 MCP servers as systemd services.

set -euo pipefail
: "${SOC_STATE_DIR:?}"; : "${SOC_COMPONENT:=mcp}"
: "${SOC_MCP_BIND_HOST:=127.0.0.1}"
STATE_FILE="${SOC_STATE_DIR}/state/${SOC_COMPONENT}.json"
SECRETS_DIR="${SOC_STATE_DIR}/secrets"
INSTALL_DIR="/opt/soc-mcp"
# PyPI release wheel, Python >=3.10, platform-independent. Verified 2026-11-28.
# Use --host/--port; deprecated SSE aliases are ineffective in this release.
readonly MCP_PROXY_VERSION="0.15.0"
readonly MCP_PROXY_SHA256="615d6bce70e20beb26de5d3a9caa5ceca70148b6962cb88fb800866f83b00b7a"
mkdir -p "${SOC_STATE_DIR}/state" "${SECRETS_DIR}" "${INSTALL_DIR}"
chmod 700 "${SECRETS_DIR}" 2>/dev/null || true

log() { printf '[mcp-deploy] %s\n' "$*"; }
write_failed() {
  jq -n --arg err "$1" '{component:"mcp",status:"failed",error:$err}' > "${STATE_FILE}"
  log "FAILED: $1"; exit 1
}
trap 'write_failed "aborted on line $LINENO"' ERR

# Server inventory: name | repo | pinned ref | port | env-key-list | entry-point (node args)
# Entry points match package.json scripts.start at each pinned ref.
# env-key-list documents what env vars integrate.sh will populate later.
# Refs are pinned commit SHAs (supply-chain: a compromised upstream repo
# cannot change what gets deployed). Bump deliberately; SHAs verified
# against each moved repo's main on 2026-11-28 (rapid7/sophos unchanged).
declare -A SERVERS=(
  [wazuh]="https://github.com/lidless-labs/wazuh-mcp.git|0d4078a615ab5a6683c4ce5d78f3abad6839b389|3001|WAZUH_URL,WAZUH_USER,WAZUH_PASSWORD|dist/mcp-bin.js"
  [thehive]="https://github.com/lidless-labs/thehive-mcp.git|2cec14ff11ec91b2a88f6eb382ffd5fa58b9f79e|3002|THEHIVE_URL,THEHIVE_API_KEY|dist/index.js"
  [cortex]="https://github.com/lidless-labs/cortex-mcp.git|7c1bc1e4f5c0d6a501934f29469f386ccc8e6bc7|3003|CORTEX_URL,CORTEX_API_KEY|dist/index.js"
  [misp]="https://github.com/lidless-labs/misp-mcp.git|747087486b52b2b8459ecac9cb208504d14f643d|3004|MISP_URL,MISP_API_KEY|dist/mcp-bin.js"
  [zeek]="https://github.com/lidless-labs/zeek-mcp.git|382fcd005f986fdc311f328f10e2f0f61cb28c9f|3005|ZEEK_LOG_DIR,ZEEK_LOG_FORMAT|dist/index.js"
  [suricata]="https://github.com/lidless-labs/suricata-mcp.git|c102f61647be90b8bff329f77e6778b980efaf55|3006|SURICATA_EVE_PATH|dist/index.js"
  [mitre]="https://github.com/lidless-labs/mitre-mcp.git|5f3e625dc3136e3b129b8f1640bf58343a7696e4|3007|MITRE_DATA_DIR|dist/cli.js mcp"
  [rapid7]="https://github.com/solomonneas/rapid7-mcp.git|a89e2da394bc7fd5cf44af2997a3b93de53b66bf|3008|RAPID7_URL,RAPID7_API_KEY|dist/index.js"
  [sophos]="https://github.com/solomonneas/sophos-mcp.git|90bc28aa34a424d904a4aa9e91cd367809f2740f|3009|SOPHOS_CLIENT_ID,SOPHOS_CLIENT_SECRET|dist/index.js"
)

# Idempotency: every systemd unit active?
all_active=1
for name in "${!SERVERS[@]}"; do
  if ! systemctl is-active --quiet "soc-mcp-${name}" 2>/dev/null; then
    all_active=0; break
  fi
done

export DEBIAN_FRONTEND=noninteractive

# Active proxy units can survive a server exiting, so also check Node on reruns.
if [[ "${all_active}" -eq 0 ]] || ! command -v node >/dev/null 2>&1 \
  || (( "$(node -v | sed 's/[v.]/ /g' | awk '{print $1}')" < 22 )); then
  log "installing deps"
  apt-get update -qq
  apt-get install -y -qq curl git ca-certificates jq openssl python3-pip python3-venv

  # Wait for DNS + connectivity (LXC may not be fully online yet)
  for _ in $(seq 1 30); do
    if curl -sf --max-time 3 https://github.com/ >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if ! command -v node >/dev/null 2>&1 || (( "$(node -v | sed 's/[v.]/ /g' | awk '{print $1}')" < 22 )); then
    log "installing Node.js 22"
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    apt-get install -y -qq nodejs
  fi
fi

# Install mcp-proxy: bridges stdio MCP servers to SSE endpoints.
# The 9 MCP server repos use stdio transport (the primary MCP transport,
# what Claude Desktop uses directly). mcp-proxy wraps each as an SSE endpoint
# so remote MCP clients can connect over HTTP.
if ! proxy_version="$(/usr/local/bin/mcp-proxy --version 2>/dev/null)" \
  || [[ "${proxy_version}" != "mcp-proxy ${MCP_PROXY_VERSION}" ]]; then
  log "installing mcp-proxy (stdio <-> SSE bridge) into /opt/mcp-proxy venv"
  python3 -m venv /opt/mcp-proxy
  proxy_tmp="$(mktemp -d)"
  # Download one exact wheel without executing package code, then verify before
  # pip installs it or resolves dependencies. Never upgrade pip implicitly.
  /opt/mcp-proxy/bin/pip download --quiet --no-deps --only-binary=:all: \
    --dest "${proxy_tmp}" "mcp-proxy==${MCP_PROXY_VERSION}"
  proxy_wheel="${proxy_tmp}/mcp_proxy-${MCP_PROXY_VERSION}-py3-none-any.whl"
  if ! printf '%s  %s\n' "${MCP_PROXY_SHA256}" "${proxy_wheel}" | sha256sum --check --status; then
    rm -rf "${proxy_tmp}"
    write_failed "mcp-proxy ${MCP_PROXY_VERSION} SHA-256 mismatch; refusing installation"
  fi
  /opt/mcp-proxy/bin/pip install --quiet --force-reinstall "${proxy_wheel}" "mcp-proxy==${MCP_PROXY_VERSION}"
  rm -rf "${proxy_tmp}"
  ln -sf /opt/mcp-proxy/bin/mcp-proxy /usr/local/bin/mcp-proxy
fi

IP="$(hostname -I | awk '{print $1}')"
ENDPOINT_HOST="${SOC_MCP_BIND_HOST}"
if [[ "${ENDPOINT_HOST}" == "0.0.0.0" || "${ENDPOINT_HOST}" == "::" ]]; then
  ENDPOINT_HOST="${IP}"
fi
# IPv6 literals need brackets in both URLs and the exact allowed Host header.
if [[ "${ENDPOINT_HOST}" == *:* && "${ENDPOINT_HOST}" != \[*\] ]]; then
  ENDPOINT_HOST="[${ENDPOINT_HOST}]"
fi
proxy_host_args=""
if [[ "${SOC_MCP_BIND_HOST}" == "0.0.0.0" || "${SOC_MCP_BIND_HOST}" == "::" ]]; then
  # Preserve PORT for systemd's EnvironmentFile expansion, just like --port.
  proxy_host_args=" --allowed-host \"${ENDPOINT_HOST}:\${PORT}\""
fi
ENDPOINTS_JSON='[]'

for name in wazuh thehive cortex misp zeek suricata mitre rapid7 sophos; do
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
ExecStart=/usr/local/bin/mcp-proxy --port \${PORT} --host ${SOC_MCP_BIND_HOST}${proxy_host_args:-} -- /usr/bin/node ${entry_point}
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

log "deployed ${#SERVERS[@]} MCP servers"
trap - ERR
