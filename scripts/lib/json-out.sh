#!/usr/bin/env bash
# scripts/lib/json-out.sh - component state files + final result JSON emitter
# Requires: jq, lib/logging.sh

: "${SOC_STATE_DIR:=/var/lib/soc-stack}"
: "${SOC_SECRETS_DIR:=${SOC_STATE_DIR}/secrets}"

secure_dir() {
  mkdir -p "$1"
  chmod 700 "$1" 2>/dev/null || true
}

# write_private_output <destination> <command to generate output> [args...]
# Rename beside the destination so readers only see complete reports. A
# destination symlink is replaced by the new file without writing to its target.
write_private_output() {
  local out="$1" contents
  shift
  contents="$("$@")" || return 1
  _soc_write_output report "${out}" <<< "${contents}"
}

# state_file <component> - print path to that component's state file
state_file() {
  printf '%s/state/%s.json\n' "${SOC_STATE_DIR}" "$1"
}

# state_set <component> <key> <value>
# Key may use dot notation for nesting (e.g., "lxc.vmid").
# Value is interpreted as JSON if it parses, else as a string.
state_set() {
  local component="$1"
  local key="$2"
  local value="$3"
  local jq_value
  if printf '%s' "${value}" | jq -e . >/dev/null 2>&1; then
    jq_value="${value}"
  else
    jq_value="$(printf '%s' "${value}" | jq -R '.')" || return 1
  fi
  state_update "${component}" --argjson v "${jq_value}" --arg key "${key}" \
    'setpath($key | split("."); $v)'
}

# state_update <component> <jq arguments...>
# Stage the edit beside the destination so the rename stays atomic.
state_update() {
  local component="$1"
  shift
  local f dir input tmp
  f="$(state_file "${component}")"
  dir="${f%/*}"
  (umask 0077; mkdir -p "${dir}") && chmod 700 "${dir}" || return 1
  input="${f}"
  [[ -f "${f}" ]] || input=/dev/stdin
  tmp="$(mktemp "${f}.XXXXXX")" || return 1
  if jq -e "$@" "${input}" <<< '{}' > "${tmp}" &&
     mv -fT -- "${tmp}" "${f}"; then
    return 0
  fi
  rm -f -- "${tmp}"
  return 1
}

# state_get <component> <key>
# Prints the value at key, or empty if missing.
state_get() {
  local component="$1"
  local key="$2"
  local f
  f="$(state_file "${component}")"
  [[ -f "${f}" ]] || return 0
  jq -r "getpath(\"${key}\" | split(\".\")) // empty" "${f}"
}

# record_integration <component> <status> <reason> [name] [already_configured]
# Reasons must be fixed messages and exclude command output and credential values.
record_integration() {
  state_update "$1" --arg status "$2" --arg reason "$3" --arg name "${4:-$1}" \
    --argjson already_configured "${5:-false}" \
    '.integration.outcomes[$name] = (
       {$name, $status, $reason}
       | if $already_configured then . + {$already_configured} else . end
     )
     | .integration.status = (
         [.integration.outcomes[].status]
         | if index("failed") != null then "failed"
           elif index("degraded") != null then "degraded"
           elif index("integrated") != null then "integrated"
           else "skipped" end
       )'
}

# component_secret_files_json <component>
component_secret_files_json() {
  local component="$1"
  local patterns=()
  case "${component}" in
    wazuh) patterns=("wazuh-*.txt") ;;
    thehive-cortex) patterns=("thehive-*.txt" "cortex-*.txt") ;;
    misp) patterns=("misp-*.txt") ;;
    mcp) patterns=("mcp-*.txt") ;;
    *) patterns=("${component}-*.txt") ;;
  esac

  local files=()
  local pattern path
  for pattern in "${patterns[@]}"; do
    while IFS= read -r path; do
      [[ -n "${path}" ]] && files+=("${path}")
    done < <(compgen -G "${SOC_SECRETS_DIR}/${pattern}" || true)
  done

  if [[ ${#files[@]} -eq 0 ]]; then
    printf '[]'
  else
    printf '%s\n' "${files[@]}" | jq -R . | jq -s .
  fi
}

redact_json() {
  jq '
    def secret_key:
      test("(password|passphrase|passwd|api_?key|token|secret|authorization|bearer|credentials?|private_?key)|(^|[^a-z0-9])(pw|pwd|pass)($|[^a-z0-9])"; "i")
      or test("[a-z0-9](Pw|Pwd|Pass)$");
    def redact:
      if type == "object" then
        with_entries(
          if (.key | ascii_downcase) == "credentials" and (.value | type) == "object" then
            .value |= redact
          elif (.key | secret_key) then
            .value = "REDACTED"
          else
            .value |= redact
          end
        )
      elif type == "array" then
        map(redact)
      elif type == "string" then
        gsub("(?<user>://[^:/@[:space:]]+:)[^@/[:space:]]+@"; "\(.user)REDACTED@")
      else
        .
      end;
    redact
  '
}

# emit_final_json <output_path> [include_secrets] [attempted_integrations_json] [selected_components_json]
# Reads all components' state files and writes a unified result JSON.
emit_final_json() {
  local out="$1"
  local include_secrets="${2:-0}"
  local attempted_integrations="${3:-null}"
  local selected_components="${4:-null}"
  local installed_at
  installed_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  secure_dir "${SOC_STATE_DIR}/state"
  secure_dir "${SOC_SECRETS_DIR}"

  local components_array='[]'
  if compgen -G "${SOC_STATE_DIR}/state/*.json" >/dev/null; then
    # Build array by processing each state file with its filename
    local json_items=()
    for f in "${SOC_STATE_DIR}"/state/*.json; do
      local component_name
      component_name="$(basename "${f}" .json)"
      local obj
      obj="$(jq --arg name "${component_name}" '{name: $name} + del(.lxc.owner_tag, .lxc.root_password_pending)' "${f}")"
      if [[ "${include_secrets}" != "1" ]]; then
        local secret_files
        secret_files="$(component_secret_files_json "${component_name}")"
        obj="$(redact_json <<< "${obj}" | jq --argjson files "${secret_files}" '. + {secret_files: $files}')"
      fi
      json_items+=("${obj}")
    done
    components_array="$(printf '%s\n' "${json_items[@]}" | jq -s '.')"
  fi

  local warnings_json="${SOC_WARNINGS_JSON:-[]}"

  write_private_output "${out}" jq \
    --arg installed_at "${installed_at}" \
    --arg soc_stack_version "${SOC_STACK_VERSION:-1.0.0}" \
    --argjson attempted "${attempted_integrations}" \
    --argjson selected "${selected_components}" \
    --argjson warnings "${warnings_json}" \
    '
    def reason($fallback):
      (strings | select(length > 0)) // $fallback;
    def integration_reason:
      if .status == "failed" then "Integration failed"
      elif .status == "degraded" then "Integration is degraded"
      elif .status == "skipped" then "Integration skipped"
      else "Integration script completed" end;
    . as $components
    | ($components | map(
      .name as $component
      | if $attempted == null or ($attempted | index($component)) != null then .
        else del(.integration, .integrations) end
    )) as $current_components
    | ($current_components | map(
      select(.status == "deployed")
      | .name as $component
      | .integration
      | if has("outcomes") then .outcomes[] else . end
      | select(.status == "integrated" or .status == "skipped" or
               .status == "degraded" or .status == "failed")
      | integration_reason as $fallback
      | {component: $component, name: (.name // $component), status,
         reason: (.reason | reason($fallback))}
    )) as $integrations
    | {
      version: "1.0",
      installed_at: $installed_at,
      soc_stack_version: $soc_stack_version,
      components: $current_components,
      integrations: $integrations,
      warnings: $warnings,
      errors: (
        [$components[] | select(.status == "failed") |
          .name as $component |
          select($selected == null or ($selected | index($component)) != null) |
          {component: .name, phase: "deployment", status,
           reason: (.error | reason("Component deployment failed"))}]
        + [$integrations[] | select(.status == "degraded" or .status == "failed") |
          . + {phase: "integration"}]
      )
    }' <<< "${components_array}"
}

# emit_mcp_config <output_path>
# Reads the mcp component's state file (if any) and writes a paste-ready
# MCP client config to <output_path>.
emit_mcp_config() {
  local out="$1"
  local mcp_state="${SOC_STATE_DIR}/state/mcp.json"

  # jq reads the state file itself so endpoint tokens stay out of argv.
  # `input` fails on an empty or unparseable state file instead of
  # writing an empty config.
  local -a input=()
  local state_expr='null'
  if [[ -f "${mcp_state}" ]]; then
    input=("${mcp_state}")
    state_expr='input'
  fi

  write_private_output "${out}" jq -n "(${state_expr} | .mcp_endpoints // []) as \$eps"' |
    {
      comment: "Paste the mcpServers block into your MCP client config (Claude Desktop, OpenClaw, etc).",
      mcpServers: ($eps | map({(.name): {
        type: "sse",
        url: .url,
        headers: { Authorization: ("Bearer " + .token) }
      }}) | add // {}),
      raw_endpoints: $eps
    }' "${input[@]}"
}
