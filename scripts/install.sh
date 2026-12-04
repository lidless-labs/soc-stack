#!/usr/bin/env bash
# content-guard: allow infrastructure/root-path file
# scripts/install.sh - SOC Stack unified Proxmox installer
# Spec: docs/design/specs/2026-05-15-soc-stack-unification-design.md

set -euo pipefail

SOC_STACK_VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"
. "${LIB_DIR}/nodejs.sh"
# shellcheck disable=SC2034
COMPONENTS_DIR="${SCRIPT_DIR}/components"

# Defaults (used by parse_args, build_manifest, deploy_one, main)
# shellcheck disable=SC2034
OPT_COMPONENTS="all"
OPT_COMPONENTS_SET="0"
declare -gA CLI_VALUE_FLAGS=()
# shellcheck disable=SC2034
OPT_PRESET="standard"
# shellcheck disable=SC2034
OPT_BRIDGE="vmbr0"
# shellcheck disable=SC2034
OPT_STORAGE=""
# shellcheck disable=SC2034
OPT_IP_MODE="dhcp"
# shellcheck disable=SC2034
OPT_IP_RANGE=""
OPT_GATEWAY=""
# shellcheck disable=SC2034
OPT_VLAN=""
# shellcheck disable=SC2034
OPT_VMID_START="0"
OPT_CI_TAG=""
# shellcheck disable=SC2034
OPT_MANIFEST=""
# shellcheck disable=SC2034
OPT_STATE_DIR="/var/lib/soc-stack"
# shellcheck disable=SC2034
OPT_JSON_OUT="/root/soc-stack.json"
# shellcheck disable=SC2034
OPT_MCP_CONFIG_OUT="/root/mcp-clients.json"
# shellcheck disable=SC2034
OPT_NAVIGATOR_OUT="/root/soc-stack-navigator.json"
OPT_LOG_FILE="/var/log/soc-stack-install.log"
# shellcheck disable=SC2034
OPT_DRY_RUN="0"
# shellcheck disable=SC2034
OPT_FORCE="0"
# shellcheck disable=SC2034
OPT_NO_INTEGRATE="0"
OPT_NON_INTERACTIVE=""
OPT_INCLUDE_SECRETS_JSON="0"
OPT_MCP_BIND_HOST="127.0.0.1"
# shellcheck disable=SC2034
OPT_EARLY_EXIT=0
# Opt-in post-install health report (issue #17). Default off.
OPT_HEALTH_REPORT="0"
OPT_HEALTH_REPORT_OUT=""
SOC_WARNINGS=()

usage() {
  cat <<EOF
soc-stack v${SOC_STACK_VERSION}

Usage:
  sudo bash install.sh [flags]

Flags:
  --components LIST     CSV of components or "all" (default: all, excludes mcp)
  --preset NAME         minimal|standard|production (default: standard)
  --bridge NAME         Proxmox bridge (default: vmbr0)
  --storage NAME        Storage pool (default: first active pool supporting rootdir)
  --ip-mode MODE        dhcp|static (default: dhcp)
  --ip-range CIDR       First IPv4 address and prefix, required for static mode
  --gateway ADDRESS     IPv4 gateway, required for static mode
  --vlan TAG            Optional VLAN tag (1-4094)
  --vmid-start N        First VMID to allocate (default: next free)
  --manifest PATH       JSON manifest; explicit flags override its fields
  --state-dir PATH      State directory (default: /var/lib/soc-stack)
  --json-out PATH       Result JSON (default: /root/soc-stack.json)
  --mcp-config-out PATH Client config when mcp is selected (default: /root/mcp-clients.json)
  --navigator-out PATH  ATT&CK Navigator coverage layer (default: /root/soc-stack-navigator.json)
  --log-file PATH       Log file (default: /var/log/soc-stack-install.log)
  --dry-run             Validate and print the plan without writing installer state
  --force               Redeploy completed components in their recorded LXCs.
                        Existing LXCs require a matching ownership tag.
  --no-integrate        Skip cross-component wiring
  --non-interactive     Hard-fail on prompts (auto when stdin not a tty)
  --include-secrets-json
                         Include raw credentials in result JSON (default: redacted)
  --mcp-bind-host HOST   MCP SSE bind host (default: 127.0.0.1; use 0.0.0.0 to expose)
  --health-report       Opt-in read-only health summary (no deploy); JSON to stdout
  --health-report-out PATH
                         Health report file (default: <state-dir>/health-report.json)
  --version             Print version and exit

Value flags accept both --flag value and --flag=value.

Exit codes:
  6  Another installer holds the lock for the selected state directory.
EOF
}

# shellcheck disable=SC2034
parse_args() {
  local flag value
  while [[ $# -gt 0 ]]; do
    flag="${1%%=*}"
    case "${flag}" in
      --components|--preset|--bridge|--storage|--ip-mode|--ip-range|--gateway|--vlan|--vmid-start|--manifest|--state-dir|--json-out|--mcp-config-out|--navigator-out|--log-file|--mcp-bind-host|--health-report-out|--ci-run-tag)
        if [[ "$1" == *=* ]]; then
          value="${1#*=}"
          shift
        else
          if [[ $# -lt 2 || "$2" == --* ]]; then
            printf 'missing value for %s\n' "${flag}" >&2
            usage >&2
            return 1
          fi
          value="$2"
          shift 2
        fi
        case "${flag}" in
          --components)     OPT_COMPONENTS="${value}"; OPT_COMPONENTS_SET="1" ;;
          --preset)         OPT_PRESET="${value}" ;;
          --bridge)         OPT_BRIDGE="${value}" ;;
          --storage)
            if [[ -z "${value}" ]]; then
              validation_error "--storage requires a Proxmox storage ID"
              return 1
            fi
            OPT_STORAGE="${value}"
            ;;
          --ip-mode)        OPT_IP_MODE="${value}" ;;
          --ip-range)       OPT_IP_RANGE="${value}" ;;
          --gateway)        OPT_GATEWAY="${value}" ;;
          --vlan)           OPT_VLAN="${value}" ;;
          --vmid-start)     OPT_VMID_START="${value}" ;;
          --ci-run-tag)         OPT_CI_TAG="${value}" ;;
          --manifest)       OPT_MANIFEST="${value}" ;;
          --state-dir)      OPT_STATE_DIR="${value}" ;;
          --json-out)       OPT_JSON_OUT="${value}" ;;
          --mcp-config-out) OPT_MCP_CONFIG_OUT="${value}" ;;
          --navigator-out)  OPT_NAVIGATOR_OUT="${value}" ;;
          --log-file)       OPT_LOG_FILE="${value}" ;;
          --mcp-bind-host)  OPT_MCP_BIND_HOST="${value}" ;;
          --health-report-out) OPT_HEALTH_REPORT_OUT="${value}" ;;
        esac
        CLI_VALUE_FLAGS["${flag}"]=1
        ;;
      *)
        case "$1" in
          --dry-run)           OPT_DRY_RUN="1"; shift ;;
          --force)             OPT_FORCE="1"; shift ;;
          --no-integrate)      OPT_NO_INTEGRATE="1"; shift ;;
          --non-interactive)   OPT_NON_INTERACTIVE="1"; shift ;;
          --include-secrets-json) OPT_INCLUDE_SECRETS_JSON="1"; shift ;;
          --health-report)     OPT_HEALTH_REPORT="1"; shift ;;
          --version)           printf 'soc-stack v%s\n' "${SOC_STACK_VERSION}"; OPT_EARLY_EXIT=1; return 0 ;;
          --help|-h)           usage; OPT_EARLY_EXIT=1; return 0 ;;
          *) printf 'unknown flag: %s\n' "$1" >&2; usage >&2; return 1 ;;
        esac
        ;;
    esac
  done

  # Auto-set non-interactive when stdin not a TTY
  if [[ -z "${OPT_NON_INTERACTIVE}" ]]; then
    [[ -t 0 ]] && OPT_NON_INTERACTIVE="0" || OPT_NON_INTERACTIVE="1"
  fi
}

validation_error() {
  printf '%s\n' "$*" >&2
}

validate_vlan_tag() {
  local tag="$1"
  [[ -z "${tag}" ]] && return 0
  if [[ ! "${tag}" =~ ^[0-9]{1,4}$ ]] || (( 10#${tag} < 1 || 10#${tag} > 4094 )); then
    validation_error "invalid vlan tag: ${tag}"
    return 1
  fi
}

validate_options() {
  if [[ -n "${OPT_CI_TAG}" && ! "${OPT_CI_TAG}" =~ ^soc-stack-ci-[a-z0-9-]+$ ]]; then
    validation_error "invalid CI ownership tag"
    return 1
  fi
  case "${OPT_PRESET}" in
    minimal|standard|production) ;;
    *) validation_error "invalid preset: ${OPT_PRESET}"; return 1 ;;
  esac

  case "${OPT_IP_MODE}" in
    dhcp|static) ;;
    *) validation_error "invalid ip mode: ${OPT_IP_MODE}"; return 1 ;;
  esac

  if [[ -z "${OPT_MANIFEST}" ]]; then
    validate_vlan_tag "${OPT_VLAN}" || return 1
    if [[ "${OPT_IP_MODE}" == "static" ]]; then
      if [[ -z "${OPT_IP_RANGE}" ]]; then
        validation_error "--ip-range is required when --ip-mode=static"
        return 1
      fi
      if [[ ! "${OPT_IP_RANGE}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
        validation_error "invalid ip range: ${OPT_IP_RANGE}"
        return 1
      fi
    fi
  fi

  if [[ ! "${OPT_VMID_START}" =~ ^[0-9]+$ ]]; then
    validation_error "invalid vmid start: ${OPT_VMID_START}"
    return 1
  fi

  if [[ -z "${OPT_MCP_BIND_HOST}" || ! "${OPT_MCP_BIND_HOST}" =~ ^[A-Za-z0-9_.:-]+$ ]]; then
    validation_error "invalid mcp bind host: ${OPT_MCP_BIND_HOST}"
    return 1
  fi
}

is_interactive_stdin() {
  [[ -t 0 || "${SOC_TEST_FORCE_TTY:-0}" == "1" ]]
}

maybe_pick_components() {
  if [[ "${OPT_NON_INTERACTIVE}" == "1" || "${OPT_COMPONENTS_SET}" == "1" || -n "${OPT_MANIFEST}" ]]; then
    return 0
  fi
  is_interactive_stdin || return 0

  local defaults=() selected=()
  local i
  for i in "${!COMPONENTS_KNOWN[@]}"; do
    defaults[i]=0
    if selection_has "${COMPONENTS_KNOWN[i]}" "${COMPONENTS_DEFAULT[@]}"; then
      defaults[i]=1
    fi
  done
  selected=("${defaults[@]}")

  while true; do
    printf '\nSelect SOC Stack components. Press Enter to continue.\n' >&2
    for i in "${!COMPONENTS_KNOWN[@]}"; do
      local mark=" "
      [[ "${selected[i]}" == "1" ]] && mark="x"
      printf '  %d) [%s] %s\n' "$((i + 1))" "${mark}" "${COMPONENTS_KNOWN[i]}" >&2
    done
    printf 'Toggle number, a=defaults, n=none, Enter=continue: ' >&2

    local choice
    IFS= read -r choice || return 0
    case "${choice}" in
      "")
        local picked=()
        for i in "${!COMPONENTS_KNOWN[@]}"; do
          [[ "${selected[i]}" == "1" ]] && picked+=("${COMPONENTS_KNOWN[i]}")
        done
        if [[ ${#picked[@]} -eq 0 ]]; then
          printf 'Select at least one component.\n' >&2
          continue
        fi
        local csv
        csv="$(IFS=,; printf '%s' "${picked[*]}")"
        OPT_COMPONENTS="${csv}"
        OPT_COMPONENTS_SET="1"
        return 0
        ;;
      a|A)
        selected=("${defaults[@]}")
        ;;
      n|N)
        for i in "${!COMPONENTS_KNOWN[@]}"; do selected[i]=0; done
        ;;
      [1-9]*)
        if [[ "${choice}" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#COMPONENTS_KNOWN[@]} )); then
          i=$((choice - 1))
          [[ "${selected[i]}" == "1" ]] && selected[i]=0 || selected[i]=1
        else
          printf 'Invalid selection: %s\n' "${choice}" >&2
        fi
        ;;
      *)
        printf 'Invalid selection: %s\n' "${choice}" >&2
        ;;
    esac
  done
}

# shellcheck disable=SC1091
source_libs() {
  export SOC_LOG_FILE="${OPT_LOG_FILE}"
  export SOC_STATE_DIR="${OPT_STATE_DIR}"
  export SOC_SECRETS_DIR="${OPT_STATE_DIR}/secrets"
  export SOC_STACK_VERSION

  source "${LIB_DIR}/logging.sh"
  source "${LIB_DIR}/secrets.sh"
  source "${LIB_DIR}/json-out.sh"
  source "${LIB_DIR}/idempotency.sh"
  source "${LIB_DIR}/network.sh"
  source "${LIB_DIR}/preflight.sh"
  source "${LIB_DIR}/lxc.sh"
  source "${LIB_DIR}/navigator.sh"
  source "${LIB_DIR}/health.sh"
}

COMPONENTS_DEFAULT=("wazuh" "thehive-cortex" "misp" "zeek-suricata" "dashboards")
# Known components in static IP offset order. Preserve these offsets when changing defaults.
COMPONENTS_KNOWN=("${COMPONENTS_DEFAULT[@]}" "mcp")

# expand_components <csv-or-all>
# Echoes space-separated component names in canonical order.
expand_components() {
  local input="$1"
  if [[ "${input}" == "all" ]]; then
    printf '%s' "${COMPONENTS_DEFAULT[*]}"
    return 0
  fi
  input="$(tr -d '[:space:]' <<< "${input}")"
  local arr=()
  # IFS=, scoped only to the read command; restored to default (space)
  # before the final join via ${arr[*]}.
  IFS=',' read -r -a arr <<< "${input}"
  printf '%s' "${arr[*]}"
}

validate_components_json() {
  local manifest="$1"
  if ! jq -e '.components | type == "array" and length > 0' <<< "${manifest}" >/dev/null; then
    printf 'manifest components must be a non-empty array\n' >&2
    return 1
  fi

  local seen=" "
  local c
  while IFS= read -r c; do
    [[ -n "${c}" ]] || { printf 'component name cannot be empty\n' >&2; return 1; }
    if [[ "${seen}" == *" ${c} "* ]]; then
      printf 'duplicate component: %s\n' "${c}" >&2
      return 1
    fi
    seen+="${c} "
    local known=0
    local k
    for k in "${COMPONENTS_KNOWN[@]}"; do
      [[ "${k}" == "${c}" ]] && { known=1; break; }
    done
    if [[ "${known}" -ne 1 ]]; then
      printf 'unknown component: %s\n' "${c}" >&2
      return 1
    fi
  done < <(jq -r '.components[]' <<< "${manifest}")
}

validate_manifest_values() {
  local manifest="$1"
  local preset ip_mode vmid_start ip_range gateway vlan
  preset="$(jq -r '.preset // empty' <<< "${manifest}")"
  ip_mode="$(jq -r '.network.ip_mode // empty' <<< "${manifest}")"
  vmid_start="$(jq -r '.vmid_start // 0' <<< "${manifest}")"
  ip_range="$(jq -r '.network.ip_range // empty' <<< "${manifest}")"
  gateway="$(jq -r '.network.gateway // empty' <<< "${manifest}")"
  vlan="$(jq -r '.network.vlan | if . == null then "" else . end' <<< "${manifest}")"

  case "${preset}" in
    minimal|standard|production) ;;
    *) printf 'invalid preset: %s\n' "${preset}" >&2; return 1 ;;
  esac
  case "${ip_mode}" in
    dhcp|static) ;;
    *) printf 'invalid ip mode: %s\n' "${ip_mode}" >&2; return 1 ;;
  esac
  if [[ "${ip_mode}" == "static" ]]; then
    if [[ -z "${ip_range}" ]]; then
      printf 'manifest network.ip_range is required when network.ip_mode=static\n' >&2
      return 1
    fi
    if [[ -z "${gateway}" ]]; then
      printf 'static mode requires --gateway or manifest network.gateway\n' >&2
      return 1
    fi
    # Reserve every registry offset, even when deploying a subset.
    allocate_ip "${ip_range}" "$((${#COMPONENTS_KNOWN[@]} - 1))" "${gateway}" >/dev/null || return 1
  fi
  if [[ ! "${vmid_start}" =~ ^[0-9]+$ ]]; then
    printf 'invalid vmid_start: %s\n' "${vmid_start}" >&2
    return 1
  fi
  validate_vlan_tag "${vlan}"
}

# build_manifest
# Returns a manifest JSON document on stdout.
#
# If OPT_MANIFEST is set, reads that file as the base and applies explicitly
# supplied CLI flags, including flags whose values match the defaults.
#
# If OPT_MANIFEST is unset, constructs the manifest from OPT_* globals as before.
#
# Returns non-zero (with stderr message) on malformed manifest or unknown component.
build_manifest() {
  local manifest

  if [[ -n "${OPT_MANIFEST}" ]]; then
    if [[ ! -f "${OPT_MANIFEST}" ]]; then
      printf 'manifest file not found: %s\n' "${OPT_MANIFEST}" >&2
      return 1
    fi
    if ! manifest="$(jq -c . "${OPT_MANIFEST}" 2>/dev/null)"; then
      printf 'manifest is not valid JSON: %s\n' "${OPT_MANIFEST}" >&2
      return 1
    fi

    if [[ "${CLI_VALUE_FLAGS[--components]:-0}" == "1" ]]; then
      if [[ "${OPT_COMPONENTS}" == "all" ]]; then
        manifest="$(jq '.components = $ARGS.positional' --args "${COMPONENTS_DEFAULT[@]}" <<< "${manifest}")"
      else
        manifest="$(jq --arg v "${OPT_COMPONENTS}" '.components = ($v | split(","))' <<< "${manifest}")"
      fi
    fi
    if [[ "${CLI_VALUE_FLAGS[--preset]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_PRESET}" '.preset = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--bridge]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_BRIDGE}" '.network.bridge = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--storage]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_STORAGE}" '.network.storage = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--ip-mode]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_IP_MODE}" '.network.ip_mode = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--ip-range]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_IP_RANGE}" '.network.ip_range = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--gateway]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_GATEWAY}" '.network.gateway = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--vlan]:-0}" == "1" ]]; then
      manifest="$(jq --arg v "${OPT_VLAN}" '.network.vlan = $v' <<< "${manifest}")"
    fi
    if [[ "${CLI_VALUE_FLAGS[--vmid-start]:-0}" == "1" ]]; then
      manifest="$(jq --argjson v "${OPT_VMID_START}" '.vmid_start = $v' <<< "${manifest}")"
    fi
    manifest="$(jq \
      --arg bridge "${OPT_BRIDGE}" \
      '.network = (.network // {}) |
       .network.bridge = (.network.bridge // $bridge) |
       .network.ip_mode = (.network.ip_mode // "dhcp") |
       .vmid_start = (.vmid_start // 0)' <<< "${manifest}")"
  else
    # Flag-only mode
    local components_list
    components_list="$(expand_components "${OPT_COMPONENTS}")"
    local components_json
    # shellcheck disable=SC2086
    components_json="$(printf '%s\n' ${components_list} | jq -R . | jq -s .)"

    manifest="$(jq -n \
      --argjson components "${components_json}" \
      --arg preset "${OPT_PRESET}" \
      --arg bridge "${OPT_BRIDGE}" \
      --arg storage "${OPT_STORAGE}" \
      --arg ip_mode "${OPT_IP_MODE}" \
      --arg ip_range "${OPT_IP_RANGE}" \
      --arg gateway "${OPT_GATEWAY}" \
      --arg vlan "${OPT_VLAN}" \
      --argjson vmid_start "${OPT_VMID_START}" \
      '{
        components: $components,
        preset: $preset,
        network: {
          bridge: $bridge,
          storage: (if $storage == "" then null else $storage end),
          ip_mode: $ip_mode,
          ip_range: (if $ip_range == "" then null else $ip_range end),
          vlan: (if $vlan == "" then null else $vlan end)
        },
        vmid_start: $vmid_start
      } | if $gateway == "" then . else .network.gateway = $gateway end')"
  fi

  validate_components_json "${manifest}" || return 1
  validate_manifest_values "${manifest}" || return 1

  printf '%s\n' "${manifest}"
}

selection_has() {
  local needle="$1"; shift
  local item
  for item in "$@"; do
    [[ "${item}" == "${needle}" ]] && return 0
  done
  return 1
}

record_warning() {
  local message="$*"
  SOC_WARNINGS+=("${message}")
  if declare -F msg_warn >/dev/null 2>&1; then
    msg_warn "${message}"
  else
    printf 'WARN: %s\n' "${message}" >&2
  fi
}

component_available_after_plan() {
  local component="$1"; shift
  selection_has "${component}" "$@" || is_completed "${component}"
}

plan_dependency_warnings() {
  local selected=("$@")
  if selection_has mcp "${selected[@]}"; then
    local peer
    for peer in wazuh thehive-cortex misp zeek-suricata; do
      component_available_after_plan "${peer}" "${selected[@]}" || \
        record_warning "mcp selected without ${peer}; related MCP environment will remain unwired until that component is deployed"
    done
  fi
  if selection_has zeek-suricata "${selected[@]}"; then
    component_available_after_plan wazuh "${selected[@]}" || \
      record_warning "zeek-suricata selected without wazuh; Zeek logs will not forward to Wazuh until Wazuh is deployed"
    component_available_after_plan misp "${selected[@]}" || \
      record_warning "zeek-suricata selected without misp; Suricata will not consume MISP rules until MISP is deployed"
  fi
  if selection_has dashboards "${selected[@]}"; then
    component_available_after_plan zeek-suricata "${selected[@]}" || \
      record_warning "dashboards selected without zeek-suricata; Vervet will start without live Zeek logs"
  fi
  if selection_has wazuh "${selected[@]}"; then
    component_available_after_plan thehive-cortex "${selected[@]}" || \
      record_warning "wazuh selected without thehive-cortex; Wazuh alerts will not forward to TheHive until TheHive is deployed"
  fi
}

warnings_json() {
  if [[ ${#SOC_WARNINGS[@]} -eq 0 ]]; then
    printf '[]'
  else
    printf '%s\n' "${SOC_WARNINGS[@]}" | jq -R . | jq -s .
  fi
}

# newest_template - select by archive version, preferring zst on equal versions.
# Input is one matching archive name or storage volume per line.
newest_template() {
  awk 'NF {
    count = split($0, path, "/")
    split(path[count], archive, "_")
    print archive[2] "\t" (path[count] ~ /[.]zst$/ ? 1 : 0) "\t" $0
  }' | LC_ALL=C sort -k1,1V -k2,2n -k3,3 | tail -n 1 | cut -f3
}

# resolve_template <storage> - print one reusable Ubuntu 22.04 volume.
# Called once by main, only when at least one component needs deployment.
resolve_template() {
  local storage="$1"
  local template available archive volumes update_stderr update_stdout update_rc
  template="$( { pveam list "${storage}" 2>/dev/null || true; } |
    awk '$1 ~ /:vztmpl\/ubuntu-22[.]04-standard_.*_amd64[.]tar[.](zst|gz|xz)$/ {print $1}' |
    newest_template)"
  if [[ -z "${template}" && "${storage}" != "local" ]]; then
    template="$( { pveam list local 2>/dev/null || true; } |
      awk '$1 ~ /:vztmpl\/ubuntu-22[.]04-standard_.*_amd64[.]tar[.](zst|gz|xz)$/ {print $1}' |
      newest_template)"
  fi
  if [[ -z "${template}" && "${OPT_DRY_RUN:-0}" == "1" ]]; then
    msg_info "[dry-run] would refresh the template index and download Ubuntu 22.04"
    printf '%s\n' 'local:vztmpl/<ubuntu-22.04-template>'
    return 0
  fi
  if [[ -z "${template}" ]]; then
    msg_info "refreshing Ubuntu 22.04 template index"
    # pveam can report a refresh failure on stderr while returning success.
    # Keep stdout visible and capture stderr independently of the exit status.
    exec {update_stdout}>&2
    update_rc=0
    update_stderr="$(pveam update 2>&1 >&"${update_stdout}")" || update_rc=$?
    exec {update_stdout}>&-
    if (( update_rc != 0 )) || grep -qi 'update failed' <<< "${update_stderr}"; then
      [[ -z "${update_stderr}" ]] || printf '%s\n' "${update_stderr}" >&2
      msg_error "template index refresh failed"
      return 1
    fi
    [[ -z "${update_stderr}" ]] || printf '%s\n' "${update_stderr}" >&2
    if ! available="$(pveam available)"; then
      msg_error "template catalog query failed"
      return 1
    fi
    archive="$(awk '$1 == "system" && $2 ~ /^ubuntu-22[.]04-standard_.*_amd64[.]tar[.](zst|gz|xz)$/ {print $2}' <<< "${available}" |
      newest_template)"
    if [[ -z "${archive}" ]]; then
      msg_error "no supported Ubuntu 22.04 template available"
      return 1
    fi
    msg_info "downloading ${archive}"
    if ! pveam download local "${archive}" >&2; then
      msg_error "template download failed: ${archive}"
      return 1
    fi
    template="local:vztmpl/${archive}"
    if ! volumes="$(pveam list local)" ||
       ! awk -v volume="${template}" '$1 == volume {found=1} END {exit !found}' <<< "${volumes}"; then
      msg_error "downloaded template volume not found: ${template}"
      return 1
    fi
  fi
  printf '%s\n' "${template}"
}

# Pull into a private sibling file so a failed transfer preserves the last copy.
pull_deploy_output() {
  local vmid="$1" remote="$2" dest="$3" tmp
  tmp="$(mktemp "${dest}.XXXXXX")" || return 1
  if pct pull "${vmid}" "${remote}" "${tmp}" --perms 0600 &&
     mv -fT -- "${tmp}" "${dest}"; then
    return 0
  fi
  rm -f -- "${tmp}"
  return 1
}

# Record the guest before promoting its saved credential. Keep both recovery
# files until the VMID and the matching root credential are in their final paths.
record_component_lxc() {
  local component="$1" vmid="$2" owner_tag="$3" preset="$4"
  local staged_root="${SOC_SECRETS_DIR}/.pending/${owner_tag}.txt"
  if ! state_update "${component}" --argjson vmid "${vmid}" --arg tag "${owner_tag}" \
       --arg host "s3-${component}" --arg preset "${preset}" \
       '{status: "failed", lxc: {vmid: $vmid, owner_tag: $tag, hostname: $host,
         root_password_pending: true}, preset: $preset}'; then
    msg_error "${component}: could not record newly created LXC ${vmid}"
    return 1
  fi
  if [[ ! -s "${staged_root}" ]] ||
     ! install -m 600 -- "${staged_root}" "${SOC_SECRETS_DIR}/${component}-lxc-root.txt"; then
    msg_error "${component}: could not recover saved root credential for LXC ${vmid}"
    return 1
  fi
  clear_state ".${component}-lxc-intent" || return 1
  rm -f -- "${staged_root}"
}

# Check configured addresses before any new guest can be created. Include
# unselected and partially deployed components since they may still own an IP.
check_static_address_conflicts() {
  local manifest="$1" bridge="$2"
  shift 2
  local -n offsets="$1"
  shift
  local ip_mode ip_range vlan
  ip_mode="$(jq -r '.network.ip_mode' <<< "${manifest}")" || return 1
  [[ "${ip_mode}" == "static" ]] || return 0
  ip_range="$(jq -r '.network.ip_range' <<< "${manifest}")" || return 1
  vlan="$(jq -r '.network.vlan // empty' <<< "${manifest}")" || return 1
  if [[ -n "${vlan}" ]]; then vlan="$((10#${vlan}))"; fi

  local -A existing=() address_owner=()
  local component vmid config containers net0 option guest_bridge guest_vlan address
  local -a net_options
  for component in "${COMPONENTS_KNOWN[@]}"; do
    address="$(state_get "${component}" lxc.ip)" || return 1
    vmid="$(state_get "${component}" lxc.vmid)" || return 1
    if [[ -e "$(state_file ".${component}-lxc-intent")" ]]; then
      vmid="$(state_get ".${component}-lxc-intent" vmid)" || return 1
    fi

    if [[ -n "${vmid}" ]]; then
      if [[ ! "${vmid}" =~ ^[1-9][0-9]*$ ]]; then
        msg_error "${component}: invalid recorded LXC ID"
        return 1
      fi
      if ! config="$(pct config "${vmid}" 2>/dev/null)"; then
        if [[ ! -v containers ]]; then containers="$(pct list)" || return 1; fi
        if awk -v vmid="${vmid}" '$1 == vmid { found = 1 } END { exit !found }' <<< "${containers}"; then
          msg_error "${component}: cannot check the network configuration of recorded LXC ${vmid}"
          return 1
        fi
        continue
      fi
      existing["${component}"]=1

      net0="$(awk '/^net0: / { sub(/^net0: /, ""); print; exit }' <<< "${config}")"
      if [[ -n "${net0}" ]]; then
        guest_bridge="" guest_vlan=""
        IFS=, read -r -a net_options <<< "${net0}"
        for option in "${net_options[@]}"; do
          case "${option}" in
            bridge=*) guest_bridge="${option#bridge=}" ;;
            tag=*) guest_vlan="${option#tag=}" ;;
            ip=*)
              # DHCP leases have no fixed address in the config. Use the
              # recorded address in that case.
              if [[ "${option}" != ip=dhcp ]]; then address="${option#ip=}"; fi
              ;;
          esac
        done
        [[ "${guest_bridge}" == "${bridge}" && "${guest_vlan}" == "${vlan}" ]] || continue
      fi
    fi
    address="${address%/*}"
    if [[ -n "${address}" ]]; then address_owner["${address}"]="${component}"; fi
  done

  local owner
  for component in "$@"; do
    # Existing and skipped guests retain their network configuration.
    [[ -z "${existing[${component}]:-}" ]] || continue
    if [[ "${OPT_FORCE}" != "1" && ! -e "$(state_file ".${component}-lxc-intent")" ]] &&
       is_completed "${component}"; then
      continue
    fi
    address="$(allocate_ip "${ip_range}" "${offsets[${component}]}")" || return 1
    address="${address%/*}"
    owner="${address_owner[${address}]:-}"
    if [[ -n "${owner}" && "${owner}" != "${component}" ]]; then
      msg_error "${component}: static address ${address} is already held by ${owner}; choose a non-overlapping static range"
      return 1
    fi
  done
}

# create_component_lxc <component> <vmid> <manifest> <index> <preset> <template cache variable>
create_component_lxc() {
  local component="$1" vmid="$2" manifest="$3" index="$4" preset="$5"
  local -n cached_template="$6"
  local bridge storage ip_mode
  bridge="$(jq -r '.network.bridge' <<< "${manifest}")" || return 1
  storage="$(jq -er '.network.storage | select(type == "string" and length > 0)' <<< "${manifest}")" || return 1
  ip_mode="$(jq -r '.network.ip_mode' <<< "${manifest}")" || return 1

  # Resolve once per run, and only if a component needs a new guest.
  if [[ ! -v cached_template ]]; then
    if ! cached_template="$(resolve_template "${storage}")"; then
      cached_template=""
    fi
  fi
  [[ -n "${cached_template}" ]] || return 1

  local net_config="name=eth0,bridge=${bridge}"
  case "${ip_mode}" in
    dhcp) net_config+=",ip=dhcp" ;;
    static)
      local ip_range ip gateway
      ip_range="$(jq -r '.network.ip_range' <<< "${manifest}")" || return 1
      gateway="$(jq -r '.network.gateway' <<< "${manifest}")" || return 1
      if ! ip="$(allocate_ip "${ip_range}" "${index}")"; then
        msg_error "${component}: static IP allocation failed for ${ip_range} index ${index}"
        return 1
      fi
      net_config+=",ip=${ip},gw=${gateway}"
      ;;
  esac

  local vlan
  vlan="$(jq -r '.network.vlan // empty' <<< "${manifest}")" || return 1
  if [[ -n "${vlan}" ]]; then
    net_config+=",tag=$((10#${vlan}))"
  fi

  local spec_lines
  spec_lines="$(SOC_PRESET="${preset}" SOC_NETWORK_CONFIG="${net_config}" SOC_STORAGE="${storage}" \
    "${COMPONENTS_DIR}/${component}/lxc-spec.sh")" || return 1

  local pct_args=() line parts
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    read -r -a parts <<< "${line}"
    pct_args+=("${parts[@]}")
  done <<< "${spec_lines}"

  if [[ "${OPT_DRY_RUN}" == "1" ]]; then
    msg_info "[dry-run] would: pct create ${vmid} ${cached_template} --hostname s3-${component} ${pct_args[*]}"
    return 0
  fi

  local uuid owner_tag
  read -r uuid < /proc/sys/kernel/random/uuid || return 1
  owner_tag="soc-stack-${uuid}"

  # Save the credential before creation, even if setup is interrupted later.
  (
    set +x
    local rootpw
    if ! rootpw="$(gen_password 24)" || [[ "${#rootpw}" != 24 ]]; then
      msg_error "${component}: could not generate LXC root password"
      return 1
    fi
    if ! SOC_SECRETS_DIR="${SOC_SECRETS_DIR}/.pending" store_secret "${owner_tag}" "${rootpw}"; then
      msg_error "${component}: could not save LXC root credential"
      return 1
    fi
  ) || return 1

  # Write an intent with the exact tag and VMID before creating the guest.
  if ! state_update ".${component}-lxc-intent" --argjson vmid "${vmid}" --arg tag "${owner_tag}" \
       '{vmid: $vmid, owner_tag: $tag}'; then
    rm -f -- "${SOC_SECRETS_DIR}/.pending/${owner_tag}.txt"
    return 1
  fi

  msg_info "creating LXC ${vmid} for ${component}"
  SOC_LXC_OWNER_TAG="${owner_tag}" SOC_CI_TAG="${OPT_CI_TAG:-}" SOC_CI_VMIDS="${SOC_STATE_DIR}/vmids" \
    lxc_create "${vmid}" "s3-${component}" "${cached_template}" "${pct_args[@]}" || return 1

  record_component_lxc "${component}" "${vmid}" "${owner_tag}" "${preset}"
}

# deploy_in_guest <component> <vmid> <preset>
deploy_in_guest() (
  local component="$1" vmid="$2" preset="$3"
  if ! install -d -m 0700 -- "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"; then
    msg_error "${component}: could not secure host state and secrets directories"
    return 1
  fi
  lxc_start "${vmid}" || return 1
  msg_info "waiting for LXC ${vmid} network"
  lxc_wait_network "${vmid}" || return 1
  # Only unset this flag after chpasswd succeeds. Retrying uses the same
  # credential, and an ordinary force redeploy leaves the guest password alone.
  local password_pending
  password_pending="$(state_get "${component}" lxc.root_password_pending)" || return 1
  if [[ "${password_pending}" == true ]]; then
    if ! (
      set +x
      local rootpw
      rootpw="$(get_secret "${component}-lxc-root")" || return 1
      [[ -n "${rootpw}" ]] || return 1
      builtin printf 'root:%s\n' "${rootpw}" | pct exec "${vmid}" -- chpasswd >/dev/null 2>&1
    ); then
      msg_error "${component}: could not set root password for LXC ${vmid}"
      return 1
    fi
    state_update "${component}" 'del(.lxc.root_password_pending)' || return 1
  fi

  if ! pct exec "${vmid}" -- install -d -m 0700 -- "${SOC_STATE_DIR}/state" "${SOC_SECRETS_DIR}"; then
    msg_error "${component}: could not secure LXC state and secrets directories"
    return 1
  fi

  msg_info "running ${component}/deploy.sh inside LXC ${vmid}"
  local remote_deploy="/tmp/${component}-deploy.sh"
  lxc_push_script "${vmid}" "${COMPONENTS_DIR}/${component}/deploy.sh" "${remote_deploy}" || return 1
  if ! pct exec "${vmid}" -- env \
      SOC_STATE_DIR="${SOC_STATE_DIR}" \
      SOC_COMPONENT="${component}" \
      SOC_PRESET="${preset}" \
      SOC_NON_INTERACTIVE=1 \
      SOC_MCP_BIND_HOST="${OPT_MCP_BIND_HOST}" \
      NODE_MAJOR_VERSION="${NODE_MAJOR_VERSION}" \
      SOC_MCP_EXTRA_SERVERS="${SOC_MCP_EXTRA_SERVERS:-0}" \
      bash "${remote_deploy}"; then
    msg_error "${component} deploy.sh failed"
    return 1
  fi

  # Keep guest output separate from the authoritative host state until verify.
  local stage remote_state="${SOC_STATE_DIR}/state/${component}.json"
  stage="$(mktemp -d "${SOC_STATE_DIR}/.deploy.XXXXXX")" || return 1
  trap 'rm -rf -- "${stage}"' EXIT
  pct exec "${vmid}" -- test -f "${remote_state}" || return 1
  pull_deploy_output "${vmid}" "${remote_state}" "${stage}/state.json" || return 1
  jq -es 'length == 1 and (.[0] | type == "object")' "${stage}/state.json" >/dev/null || return 1

  local remote_secrets remote filename
  remote_secrets="$(pct exec "${vmid}" -- bash -c '
    cd -- "$1" || exit 1
    for file in *; do
      if [[ -f "${file}" ]]; then printf "%s\n" "${file}"; fi
    done
  ' list-secrets "${SOC_SECRETS_DIR}")" || return 1
  mkdir "${stage}/secrets" || return 1
  while IFS= read -r filename; do
    # LXC root credentials belong solely to the host.
    [[ -n "${filename}" && "${filename}" != */* && "${filename}" != *-lxc-root.txt ]] || continue
    remote="${SOC_SECRETS_DIR}/${filename}"
    pull_deploy_output "${vmid}" "${remote}" "${stage}/secrets/${filename}" || return 1
  done <<< "${remote_secrets}"

  msg_info "verifying ${component}"
  local remote_verify="/tmp/${component}-verify.sh"
  lxc_push_script "${vmid}" "${COMPONENTS_DIR}/${component}/verify.sh" "${remote_verify}" || return 1
  local attempt
  for attempt in 1 2 3; do
    if pct exec "${vmid}" -- bash "${remote_verify}" "${SOC_STATE_DIR}"; then
      break
    fi
    if (( attempt == 3 )); then
      msg_error "${component} verify.sh failed after ${attempt} attempts"
      return 1
    fi
    msg_warn "verify attempt ${attempt}/3 failed for ${component}, retrying in 30s"
    sleep 30
  done

  local ip
  ip="$(lxc_ip "${vmid}")" || return 1
  for filename in "${stage}/secrets/"*; do
    [[ -f "${filename}" ]] || continue
    chmod 600 "${filename}" && mv -fT -- "${filename}" "${SOC_SECRETS_DIR}/${filename##*/}" || return 1
  done

  state_update "${component}" --slurpfile guest "${stage}/state.json" \
    --arg ip "${ip}" --arg preset "${preset}" '
      $guest[0] + {status: "deployed", preset: $preset,
        lxc: (.lxc + if $ip == "" then {} else {ip: $ip} end)}
    '
)

# deploy_one <component> <manifest_json> <index> <template cache variable>
deploy_one() {
  local component="$1" manifest="$2" index="$3" template_cache="$4"
  msg_info "==== ${component} ===="

  local intent=".${component}-lxc-intent" record="${component}" field="lxc."
  if [[ -e "$(state_file "${intent}")" ]]; then
    record="${intent}"
    field=""
  fi

  local preset vmid owner_tag
  preset="$(jq -r '.preset' <<< "${manifest}")" || return 1
  vmid="$(state_get "${record}" "${field}vmid")" || return 1
  local root_file="${SOC_SECRETS_DIR}/${component}-lxc-root.txt"

  if [[ "${record}" == "${component}" ]] &&
     is_completed "${component}" && [[ "${OPT_FORCE}" != "1" ]]; then
    if [[ -n "${vmid}" && ! -s "${root_file}" ]]; then
      msg_error "${component}: missing saved root credential for LXC ${vmid}"
      return 1
    fi
    msg_ok "${component} already deployed (state status=deployed); skipping"
    return 0
  fi

  local reuse=0 expected_hostname=""
  if [[ -n "${vmid}" || "${record}" == "${intent}" ]]; then
    if [[ ! "${vmid}" =~ ^[1-9][0-9]*$ ]]; then
      msg_error "${component}: invalid recorded LXC ID"
      return 1
    fi
    owner_tag="$(state_get "${record}" "${field}owner_tag")" || return 1
    if [[ "${record}" == "${intent}" ]]; then
      if [[ ! "${owner_tag}" =~ ^soc-stack-[0-9a-f-]+$ ]]; then
        msg_error "${component}: invalid recovery tag for LXC ${vmid}"
        return 1
      fi
      expected_hostname="s3-${component}"
    fi
    if lxc_exists "${vmid}"; then
      if [[ -n "${OPT_CI_TAG:-}" ]]; then
        msg_error "${component}: CI run cannot reuse recorded LXC ${vmid}"
        return 1
      fi
      if [[ "${owner_tag}" != soc-stack-* ]] || ! lxc_has_tag "${vmid}" "${owner_tag}" "${expected_hostname}"; then
        msg_error "${component}: cannot verify ownership of recorded LXC ${vmid}"
        return 1
      fi
      reuse=1
    else
      # A failed status command does not establish that the guest is gone.
      local containers
      if ! containers="$(pct list)" || awk -v vmid="${vmid}" '
          $1 == vmid { found = 1 }
          END { exit !found }
        ' <<< "${containers}"; then
        msg_error "${component}: cannot confirm recorded LXC ${vmid} is missing"
        return 1
      fi
      msg_warn "${component}: recorded LXC ${vmid} is missing, allocating a new LXC"
    fi
  fi

  if (( reuse )); then
    if [[ "${record}" == "${intent}" ]]; then
      root_file="${SOC_SECRETS_DIR}/.pending/${owner_tag}.txt"
    fi
    if [[ ! -s "${root_file}" ]]; then
      msg_error "${component}: missing saved root credential for LXC ${vmid}"
      return 1
    fi
    if [[ "${OPT_DRY_RUN}" == "1" ]]; then
      msg_info "[dry-run] would redeploy in LXC ${vmid}"
      return 0
    fi
    msg_info "reusing LXC ${vmid} for ${component}"
    if [[ "${record}" == "${intent}" ]]; then
      record_component_lxc "${component}" "${vmid}" "${owner_tag}" "${preset}" || return 1
    else
      state_set "${component}" status failed || return 1
    fi
  else
    if [[ "${record}" == "${intent}" && "${OPT_DRY_RUN}" != "1" ]]; then
      clear_state "${intent}" && rm -f -- "${SOC_SECRETS_DIR}/.pending/${owner_tag}.txt" || return 1
    fi
    local vmid_start
    vmid_start="$(jq -r '.vmid_start // 0' <<< "${manifest}")" || return 1
    [[ "${vmid_start}" != "0" ]] || vmid_start=200
    vmid="$(next_vmid "${vmid_start}")" || return 1
    create_component_lxc "${component}" "${vmid}" "${manifest}" "${index}" "${preset}" "${template_cache}" || return 1
    [[ "${OPT_DRY_RUN}" != "1" ]] || return 0
  fi

  deploy_in_guest "${component}" "${vmid}" "${preset}" || return 1
  msg_ok "${component} deployed successfully"
}

# deploy_exit_status <failures> <successes>
# Exit-code contract: 0 = all deployed, 3 = all requested components failed,
# 5 = mixed state (some deployed, some failed). 4 (integration failed) is
# applied by main() after the integration phase.
deploy_exit_status() {
  local failures="$1"
  local successes="$2"
  if (( failures > 0 )); then
    if (( successes > 0 )); then
      printf '5'
    else
      printf '3'
    fi
  else
    printf '0'
  fi
}

# integrate_all <selected components...>
# Records integration.status in each component's state file and returns
# non-zero if any integration failed or degraded (drives exit codes 4/5).
integrate_all() {
  SOC_RUN_INTEGRATIONS=()
  if [[ "${OPT_NO_INTEGRATE}" == "1" ]]; then
    msg_info "skipping integration phase (--no-integrate)"
    return 0
  fi
  local comp_name f
  local failures=0
  for comp_name in "$@"; do
    f="${COMPONENTS_DIR}/${comp_name}/integrate.sh"
    [[ -x "${f}" ]] || continue
    if ! is_completed "${comp_name}"; then
      msg_info "skipping integrate.sh for ${comp_name} (not deployed)"
      continue
    fi
    # Discard the previous outcome before asking the script to record this run.
    if ! state_update "${comp_name}" 'del(.integration)'; then
      msg_error "${comp_name}: could not clear the previous integration outcome"
      failures=$((failures + 1))
      continue
    fi
    SOC_RUN_INTEGRATIONS+=("${comp_name}")

    local vmid owner_tag
    if ! vmid="$(state_get "${comp_name}" lxc.vmid)" ||
       ! owner_tag="$(state_get "${comp_name}" lxc.owner_tag)" ||
       [[ ! "${vmid}" =~ ^[1-9][0-9]*$ || "${owner_tag}" != soc-stack-* ]] ||
       ! lxc_has_tag "${vmid}" "${owner_tag}"; then
      msg_error "${comp_name}: skipping integration because LXC ownership could not be verified"
      record_integration "${comp_name}" failed "LXC ownership could not be verified" ||
        msg_error "${comp_name}: could not record failed integration"
      failures=$((failures + 1))
      continue
    fi
    msg_info "running ${comp_name}/integrate.sh"
    local script_failed=0 integration_status
    SOC_STATE_DIR="${SOC_STATE_DIR}" "${f}" || script_failed=1
    integration_status="$(state_get "${comp_name}" integration.status)" || script_failed=1
    case "${script_failed}:${integration_status}" in
      0:integrated|0:skipped)
        continue
        ;;
      0:)
        if record_integration "${comp_name}" skipped "Integration script recorded no wiring outcome"; then
          continue
        fi
        ;;
      *:degraded|*:failed)
        ;;
      *)
        record_integration "${comp_name}" failed "Integration script failed" ||
          msg_error "${comp_name}: could not record failed integration"
        ;;
    esac
    record_warning "${comp_name} integration did not complete successfully"
    failures=$((failures + 1))
  done
  [[ "${failures}" -eq 0 ]]
}

main() (
  parse_args "$@" || return 2
  [[ "${OPT_EARLY_EXIT}" == "1" ]] && return 0
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'missing dependency: python3 (install with: apt-get install -y python3)\n' >&2
    return 1
  fi

  # Opt-in health report: read-only path, skips deploy/integrate entirely.
  if [[ "${OPT_HEALTH_REPORT}" == "1" ]]; then
    source_libs
    check_root || return 1
    run_health_report
    return $?
  fi

  validate_options || return 2
  source_libs
  check_root || return 1

  if [[ "${OPT_DRY_RUN}" == "1" ]]; then
    export SOC_LOG_FILE=/dev/null
  else
    # Hold the lock through deployment, integration, and result publication.
    # The main subshell closes the descriptor on every exit path.
    local lock_fd lock_status lock_umask lock_file="${SOC_STATE_DIR}/.install.lock"
    if ! command -v flock >/dev/null ||
       ! (umask 0077; mkdir -p -- "${SOC_STATE_DIR}") ||
       [[ ! -O "${SOC_STATE_DIR}" ]] ||
       ! chmod 700 -- "${SOC_STATE_DIR}"; then
      msg_error "cannot secure installer lock directory ${SOC_STATE_DIR}"
      return 1
    fi
    if [[ -L "${lock_file}" || ( -e "${lock_file}" && ( ! -f "${lock_file}" || ! -O "${lock_file}" ) ) ]]; then
      msg_error "installer lock must be a regular file owned by the installer user"
      return 1
    fi
    lock_umask="$(umask)"
    umask 0077
    if ! exec {lock_fd}>>"${lock_file}" || ! chmod 600 -- "${lock_file}"; then
      msg_error "cannot open private installer lock in ${SOC_STATE_DIR}"
      return 1
    fi
    umask "${lock_umask}"
    flock -n -E 6 "${lock_fd}" || {
      lock_status="$?"
      if [[ "${lock_status}" == 6 ]]; then
        msg_error "another installer is already running for ${SOC_STATE_DIR}"
        return 6
      fi
      msg_error "cannot acquire installer lock in ${SOC_STATE_DIR}"
      return 1
    }
  fi

  maybe_pick_components || return 2
  msg_info "soc-stack v${SOC_STACK_VERSION} starting"

  # Pre-flight
  check_proxmox_version || return 1
  [[ "${OPT_DRY_RUN}" == "1" ]] || bootstrap_deps || return 1
  check_deps          || return 1

  # Validate the same network settings used by the deployment plan.
  local manifest bridge storage
  manifest="$(build_manifest)" || return 2
  bridge="$(jq -er '.network.bridge | strings | select(test("[[:space:][:cntrl:]]") | not)' <<< "${manifest}")" || {
    msg_error "manifest network.bridge must be an interface name without whitespace"
    return 1
  }
  # Validate the JSON string before command substitution can strip newlines.
  storage="$(jq -er '
    .network.storage |
    if . == null then ""
    else strings | select(test("^[A-Za-z][A-Za-z0-9_.-]*[A-Za-z0-9]\\z"))
    end
  ' <<< "${manifest}")" || {
    msg_error "manifest network.storage must be a valid Proxmox storage ID"
    return 2
  }
  check_bridge "${bridge}" || return 1
  if [[ -z "${storage}" ]]; then
    storage="$(detect_storage)" || return 1
  fi
  check_storage "${storage}" || return 1
  manifest="$(jq --arg storage "${storage}" '.network.storage = $storage' <<< "${manifest}")" || return 2

  if [[ "${OPT_DRY_RUN}" == "1" ]]; then
    msg_info "[dry-run] effective manifest:"
    jq <<< "${manifest}"
  fi

  # Deploy each requested component.
  local exit_status=0
  local components_arr=()
  while IFS= read -r line; do
    [[ -n "${line}" ]] && components_arr+=("${line}")
  done < <(jq -r '.components[]' <<< "${manifest}")

  local component template
  local component_index
  local -A component_offsets=()
  for component_index in "${!COMPONENTS_KNOWN[@]}"; do
    component_offsets["${COMPONENTS_KNOWN[component_index]}"]="${component_index}"
  done
  check_static_address_conflicts "${manifest}" "${bridge}" component_offsets "${components_arr[@]}" || return 1

  msg_info "deploy plan: ${components_arr[*]}"
  plan_dependency_warnings "${components_arr[@]}"

  local deploy_failures=0
  local deploy_successes=0
  for component in "${components_arr[@]}"; do
    if deploy_one "${component}" "${manifest}" "${component_offsets[${component}]}" template; then
      deploy_successes=$((deploy_successes + 1))
    else
      msg_error "${component} deployment failed"
      if [[ "${OPT_DRY_RUN}" != "1" ]]; then
        state_set "${component}" status failed ||
          msg_error "${component}: could not record failed state"
      fi
      deploy_failures=$((deploy_failures + 1))
    fi
  done

  exit_status="$(deploy_exit_status "${deploy_failures}" "${deploy_successes}")"

  [[ "${OPT_DRY_RUN}" != "1" ]] || return "${exit_status}"

  # Integration phase
  local integrate_ok=1
  local -a SOC_RUN_INTEGRATIONS=()
  integrate_all "${components_arr[@]}" || integrate_ok=0
  if (( integrate_ok == 0 )) && (( exit_status == 0 )); then
    exit_status=4
  fi

  # Emit results
  SOC_WARNINGS_JSON="$(warnings_json)" \
    emit_final_json "${OPT_JSON_OUT}" "${OPT_INCLUDE_SECRETS_JSON}" \
      "$(jq -nc '$ARGS.positional' --args "${SOC_RUN_INTEGRATIONS[@]}")" \
      "$(jq -c '.components' <<< "${manifest}")"
  msg_ok "result JSON written to ${OPT_JSON_OUT}"

  if selection_has mcp "${components_arr[@]}"; then
    emit_mcp_config "${OPT_MCP_CONFIG_OUT}"
    msg_ok "MCP client config written to ${OPT_MCP_CONFIG_OUT}"
  fi

  if [[ -n "${OPT_NAVIGATOR_OUT}" ]]; then
    emit_navigator_layer "${OPT_NAVIGATOR_OUT}"
    msg_ok "ATT&CK Navigator layer written to ${OPT_NAVIGATOR_OUT}"
  fi

  return "${exit_status}"
)

# Only run main when executed (not when sourced for tests)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]] && [[ -z "${SOC_TEST_MODE:-}" ]]; then
  main "$@"
fi
