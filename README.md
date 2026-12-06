<!-- content-guard: allow infrastructure/root-path file -->
# SOC Stack

## What it does

SOC Stack installs a security operations center (SOC) lab on a Proxmox VE host. It runs Wazuh, TheHive and Cortex, MISP, Zeek and Suricata, and dashboards in separate component containers. A single optional container hosts Model Context Protocol (MCP) servers.

This guide covers the current source on `main`. The latest tagged release is [v1.0.0](https://github.com/lidless-labs/soc-stack/releases/tag/v1.0.0).

## Install

Run the installer as root on a Proxmox VE host. The version check accepts Proxmox VE 7 and later. You need a network bridge, storage for container volumes and an Ubuntu 22.04 amd64 LXC template, and outbound access for downloads. The installer can download the template and install missing host tools (`jq`, `curl`, `wget`, and `openssl`). Allow at least 12 GiB of RAM and 120 GB of container disk allocations for the full stack at the `minimal` preset, plus headroom for the host and template.

For an install from GitHub, clone the repository and check out a reviewed commit or tag. Obtain the full commit SHA from the revision you reviewed before running these commands. Replace the example SHA with that value. To check out a tag, replace the argument to `git checkout` with the reviewed tag and keep the expected commit SHA in the verification step.

```bash
expected_commit=0123456789abcdef0123456789abcdef01234567
git clone https://github.com/lidless-labs/soc-stack.git &&
  cd soc-stack &&
  git checkout --detach "$expected_commit" &&
  test "$(git rev-parse HEAD)" = "$expected_commit" &&
  sudo bash install.sh --components all --preset minimal --dry-run --no-integrate
```

For the latest development version, the default clone tracks main. On the Proxmox host, clone the source and preview the plan.

```bash
git clone --branch main https://github.com/lidless-labs/soc-stack.git
cd soc-stack
sudo bash install.sh --components all --preset minimal --dry-run --no-integrate
```

The preview can prepare host dependencies and the template and write output files. After the preview succeeds, deploy the same selection and configure integrations.

```bash
sudo bash install.sh --components all --preset minimal
```

In a local terminal, omitting both `--components` and `--manifest` opens the component picker with the five default components selected. Toggle `mcp` to include it. With piped input or `--non-interactive`, the installer skips the picker and uses the same default selection.

## Configure

| Option | Behavior |
| --- | --- |
| `--components LIST` | Select the five default components with `all` or provide a comma-separated list of component IDs. Include `mcp` explicitly to deploy it. |
| `--preset NAME` | Select `minimal`, `standard` (default), or `production` resource allocations. |
| `--bridge NAME`, `--storage NAME` | Select the bridge and container storage. The bridge defaults to `vmbr0`. When no storage is specified, the installer selects the first active pool that supports `rootdir`. |
| `--ip-mode MODE` | Use `dhcp` (default) or `static`. |
| `--ip-range CIDR`, `--gateway ADDRESS` | Set the first IPv4 address and prefix, and the gateway. Both are required for static mode. |
| `--vlan TAG` | Tag the container network interface with a VLAN ID from 1 to 4094. |
| `--manifest PATH` | Read the component selection, preset, and network settings from JSON. Flags given on the command line override the matching manifest fields, even when the flag value equals the default. |
| `--force`, `--no-integrate` | Redeploy selected components already marked deployed, or skip the integration phase, respectively. |
| `--health-report` | Check an existing installation and emit a read-only health summary. |
| `--help` | Show the full option list, including output paths. |

Value flags accept either `--flag value` or `--flag=value`. This dry run shows a static configuration for MISP.

```bash
sudo bash install.sh --dry-run --components=misp --ip-mode=static \
  --ip-range=192.0.2.10/24 --gateway=192.0.2.1 --vlan=120
```

For a JSON manifest, set the same options with `network.ip_mode`, `network.ip_range`, `network.gateway`, and `network.vlan`. The first address in the range goes to Wazuh, followed by TheHive+Cortex, MISP, Zeek+Suricata, and dashboards. MCP gets the sixth address when selected. MISP gets `192.0.2.12/24` in the example above, even when it is the only selected component. Reserve six consecutive usable addresses in the subnet and choose a usable gateway in the same subnet outside that block. The installer applies these network settings when it creates containers. Existing containers keep their addresses. If a new address overlaps one held by another stack component on the same bridge and VLAN, the installer stops before creating any containers and names both components.

The installer skips components whose state already says `deployed` unless you pass `--force`. It stores per-component state under `/var/lib/soc-stack/state/` by default. See the [installer source](scripts/install.sh) for flag handling and exit codes.

By default, the installer writes these files in root's home directory:

| File | Contents |
| --- | --- |
| `soc-stack.json` | Deployment results, endpoints, integrations, warnings, and errors. The result redacts credentials by default. |
| `mcp-clients.json` | SSE client configuration with bearer tokens, written only when `mcp` is selected. |
| `soc-stack-navigator.json` | An ATT&CK Navigator layer generated from deployment state and declared coverage. |

Use `--json-out`, `--mcp-config-out`, and `--navigator-out` to choose output paths. Generated secret files go under `/var/lib/soc-stack/secrets/` by default. Treat those files, component state, and the MCP client configuration as private.

### Result JSON

The result `components` array contains the saved deployment state. The
`integrations` array lists this run's wiring outcomes for selected components.
Each entry has `component`, `name`, `status`, and `reason`. A component can
record separate outcomes for several connections. With `--no-integrate`,
the array is empty.

| Integration status | Meaning |
| --- | --- |
| `integrated` | Wiring is in place and verified, including a verified connection on a rerun. |
| `skipped` | The link does not apply or no wiring or connection check is needed. |
| `degraded` | A prerequisite is missing, a wiring command failed, or a connection check failed. |
| `failed` | The installer could not verify container ownership or the script exited nonzero without a link failure outcome. |

Each `errors` entry contains `component`, `phase` (`deployment` or
`integration`), `status`, and `reason`. Integration errors also include
`name` and cover both `degraded` and `failed` outcomes.

An otherwise successful installation exits 0 when its integrations succeed or
are skipped. It exits 4 when deployment succeeds but an integration is
degraded or failed. A mix of successful and failed deployments still exits 5.

## Components

| Component ID | Services |
| --- | --- |
| `wazuh` | Wazuh Manager, Indexer, and Dashboard for alerts and endpoint monitoring. |
| `thehive-cortex` | TheHive for case management and Cortex for observable analysis, backed by Elasticsearch and Cassandra. |
| `misp` | MISP for threat intelligence, with MariaDB, Redis, and MISP modules. |
| `zeek-suricata` | Zeek network telemetry and Suricata intrusion detection. |
| `dashboards` | Vervet and Hotwash behind Nginx. |
| `mcp` (opt-in) | MCP servers exposed as Server-Sent Events (SSE) through `mcp-proxy`. |

The integration phase configures available peers after deployment. Wazuh forwards alerts to TheHive, TheHive connects to Cortex, MISP supplies rules to Suricata, and a Wazuh agent forwards Zeek logs. If selected, MCP configures connections to the deployed services.

## Using the MCP servers

Run the Lidless Labs MCP servers on the machine that runs your MCP client. Configure the client to launch each server over stdio and use the deployed service addresses from `soc-stack.json`. The server guide lists the repositories and environment variables. [MCP server guide](mcp-servers/README.md)

Read the generated credentials from the installer's private secrets directory, `/var/lib/soc-stack/secrets/` by default. Wazuh uses the API username `wazuh` and the password in `wazuh-api.txt`. TheHive, Cortex, and MISP use `thehive-apikey.txt`, `cortex-apikey.txt`, and `misp-apikey.txt`, respectively.

For a shared team endpoint, include `mcp` in the component list, for example `--components wazuh,thehive-cortex,misp,mcp`. The MCP LXC binds to loopback by default, and its SSE endpoints use plain HTTP. The bearer tokens in `mcp-clients.json` travel in clear text, so keep the default bind and reach the endpoints through an SSH tunnel or a reverse proxy that terminates TLS. Use `--mcp-bind-host` with a non-loopback address only on a network segment you trust, and import the SSE URLs and bearer tokens from `mcp-clients.json` into your clients. The installer pins the hosted server revisions in the [MCP server registry](scripts/components/mcp/servers.lib.sh).

Zeek and Suricata MCP servers need filesystem access to the logs. Run them in the `zeek-suricata` container or on a host with those log paths available. The shared MCP LXC reports those integrations as `skipped` when it cannot read the logs.

The optional MCP LXC serves these seven repositories by default.

| Server | Repository | SSE port |
| --- | --- | --- |
| Wazuh | `lidless-labs/wazuh-mcp` | 3001 |
| TheHive | `lidless-labs/thehive-mcp` | 3002 |
| Cortex | `lidless-labs/cortex-mcp` | 3003 |
| MISP | `lidless-labs/misp-mcp` | 3004 |
| Zeek | `lidless-labs/zeek-mcp` | 3005 |
| Suricata | `lidless-labs/suricata-mcp` | 3006 |
| MITRE ATT&CK | `lidless-labs/mitre-mcp` | 3007 |

Set `SOC_MCP_EXTRA_SERVERS=1` in the installer environment to opt in to the archived `rapid7-mcp` and `sophos-mcp` repositories on ports 3008 and 3009. Use `--force` with `--components mcp` to change the selection for an existing MCP deployment. The Git submodules in this checkout provide Bats and its test helpers.

## Safety

Use a dedicated lab host for live installs. Keep the generated credentials and token-bearing MCP configuration out of shared logs and version control. Run integration tests only on a dedicated test host, where their teardown can remove test containers. For vulnerability reporting, see the [security policy](SECURITY.md).

## Why not Security Onion, DetectionLab, or manual LXC builds?

| Stack | Target platform | Included stack | AI / MCP integration |
| --- | --- | --- | --- |
| **soc-stack** | Single Proxmox VE host (unprivileged LXCs) | Wazuh, TheHive, Cortex, MISP, Zeek, Suricata, pre-wired | Ships 7 default MCP servers wired to the stack |
| Security Onion | Dedicated VM or bare metal | Elastic, Suricata, Zeek, Playbook, Strelka | Manual add-ons |
| DetectionLab | Vagrant / Packer VMs | Windows AD domain + Splunk + Zeek + osquery | None |
| Hand-built LXCs | Proxmox VE | Custom per builder | Days of manual API key wiring |

Use Security Onion when you want a monolithic enterprise NSM appliance in one VM. Use `soc-stack` when you already run Proxmox VE and want separate, inspectable LXC containers for Wazuh, TheHive, Cortex, MISP, Zeek, and Suricata wired together with MCP servers in one non-interactive run.

## FAQ

**How much RAM and disk does a Proxmox host need for `soc-stack`?**
Plan for a multi-container Proxmox host with enough headroom for Wazuh Indexer, TheHive, MISP, and sensors (see the sizing presets in the installer configuration above).

**Does `soc-stack` expose services to the public internet?**
No. Containers deploy on your private Proxmox bridge with generated local credentials written to `/root/soc-stack.json`.

**Can I query the deployed stack from Claude Code, Cursor, or Codex?**
Yes. The installer generates an MCP client configuration file pointing at the deployed Wazuh, MISP, Suricata, Zeek, TheHive, Cortex, and MITRE MCP servers.

## Part of Lidless Labs

`soc-stack` is the flagship lab of [Lidless Labs](https://lidless.dev) ([GitHub](https://github.com/lidless-labs)). Individual tools bundled or paired with the stack:

- [wazuh-mcp](https://github.com/lidless-labs/wazuh-mcp) - read-only Wazuh SIEM/XDR alerts, agents, and CVE queries over MCP
- [thehive-mcp](https://github.com/lidless-labs/thehive-mcp) - TheHive 5 case management and alert triage over MCP
- [cortex-mcp](https://github.com/lidless-labs/cortex-mcp) - Cortex observable enrichment and confirm-gated responders over MCP
- [misp-mcp](https://github.com/lidless-labs/misp-mcp) - MISP threat intelligence search and IOC correlation over MCP
- [vervet](https://github.com/lidless-labs/vervet) - Zeek and Suricata threat hunting with explainable per-host risk scoring

## Development

Run the local CI checks from the repository root:

```bash
./scripts/verify
```

The script initializes the Bats submodules if needed, runs [unit tests](tests/unit/) with mocked Proxmox commands, runs ShellCheck at warning severity, and validates the component manifests with `jq`. To run only the unit suite after initializing submodules, use `./tests/unit/run.sh`.

The [CI workflow](.github/workflows/ci.yml) skips Markdown-only pushes and pull requests. Its Proxmox [integration tests](tests/integration/) run by manual workflow dispatch on the dedicated self-hosted runner.

- [Playbooks](playbooks/) cover alert triage and vulnerability remediation. [Cases](cases/) contains a case template and a worked example.
- [Tools](tools/) include the Navigator layer exporter, a Debian package file verifier, and CI test-runner setup and cleanup scripts.
- See the [component guide](docs/adding-a-component.md) for the installer interface and [contribution guide](CONTRIBUTING.md) for development conventions.

[MIT license](LICENSE)
