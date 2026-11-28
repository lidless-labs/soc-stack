#!/usr/bin/env bats

load helpers/load.bash

# Read only the declaration. Sourcing deploy.sh would provision services.
@test "MCP inventory uses canonical URLs and full commit pins" {
  local inventory name repo ref port env_keys
  inventory="$(sed -n '/^declare -A SERVERS=(/,/^)/p' "${REPO_ROOT}/scripts/components/mcp/deploy.sh")"
  [[ -n "${inventory}" ]]
  eval "${inventory}"
  [[ "${#SERVERS[@]}" -eq 9 ]]

  for name in wazuh thehive cortex misp zeek suricata mitre; do
    IFS='|' read -r repo ref port env_keys <<< "${SERVERS[$name]}"
    [[ "${repo}" == "https://github.com/lidless-labs/${name}-mcp.git" ]]
    [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]
  done

  for name in rapid7 sophos; do
    IFS='|' read -r repo ref port env_keys <<< "${SERVERS[$name]}"
    [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]
  done
}
