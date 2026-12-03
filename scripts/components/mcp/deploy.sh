#!/usr/bin/env bash
# scripts/components/mcp/deploy.sh
# Runs INSIDE the mcp LXC. Idempotent. Installs 7 MCP servers by default (9 with opt-in) as systemd services.
# NODE_MAJOR_VERSION is supplied by the orchestrator from scripts/lib/nodejs.sh.

set -euo pipefail
: "${NODE_MAJOR_VERSION:?NODE_MAJOR_VERSION must be supplied by the orchestrator}"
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

nodejs_needs_install() {
  if ! command -v node >/dev/null 2>&1; then
    return 0
  fi
  local installed_major
  installed_major="$(node -v | sed 's/[v.]/ /g' | awk '{print $1}')"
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

cleanup_nodesource_config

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
    install_nodejs_from_nodesource
  fi
fi

# Install mcp-proxy: bridges stdio MCP servers to SSE endpoints.
# The MCP server repos use stdio transport (the primary MCP transport,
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
      echo "MCP_PROXY_AUTH_TOKEN=${token}"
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
  # mcp-proxy 0.15 enables bearer auth only from MCP_PROXY_AUTH_TOKEN. Earlier
  # deploys wrote only MCP_BEARER_TOKEN, so set it on existing files as well.
  # Rebuild rather than sed, matching integrate.sh: values never enter an expression.
  env_tmp="$(mktemp "${env_file}.XXXXXX")"
  grep -v '^MCP_PROXY_AUTH_TOKEN=' "${env_file}" > "${env_tmp}" || true
  printf 'MCP_PROXY_AUTH_TOKEN=%s\n' "${token}" >> "${env_tmp}"
  chmod 600 "${env_tmp}"
  mv "${env_tmp}" "${env_file}"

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

  ENDPOINTS_JSON="$(jq --arg n "${name}" --arg url "http://${ENDPOINT_HOST}:${port}/sse" --rawfile tok "${token_file}" \
    '. + [{name:$n, url:$url, token:($tok | sub("\n+$"; ""))}]' <<< "${ENDPOINTS_JSON}")"
done

jq \
  --arg ip "${IP}" \
  --arg bind_host "${SOC_MCP_BIND_HOST}" \
  '{
    component: "mcp",
    status: "deployed",
    host_ip: $ip,
    bind_host: $bind_host,
    mcp_endpoints: .,
    services: (map("soc-mcp-" + .name))
  }' <<< "${ENDPOINTS_JSON}" > "${STATE_FILE}"

log "deployed ${#MCP_SERVERS[@]} MCP servers"
trap - ERR
