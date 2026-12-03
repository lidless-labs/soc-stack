# Deployment artifact pins

Recorded on 2026-11-28. Seven image digests and the mcp-proxy wheel checksum
were independently verified in Cloud. The Wazuh checksum and Elasticsearch
digest were supplied by the operator from checks outside Cloud and were not
independently fetched or verified here. Network settings were not changed.

Pins live once per component in its `deploy.sh` so the
standalone script copied into an LXC carries its own trust anchors. MCP server
Git pins are managed separately; this change leaves that inventory untouched.
Node.js repository setup is outside this change.

## Container images

Compose references include both the human-readable tag and the immutable digest.
The digest controls the bytes, even if an upstream moves a tag. The first seven
rows are registry manifest/index SHA-256 values verified by hashing the returned
manifest bytes and comparing the registry's Docker-Content-Digest header. Their
indexes include Linux amd64; Cortex 3.1.8 is a single Linux amd64 manifest (its config blob was also checked).
Keep MISP within major version 2 and Wazuh within 4.9 for this issue.

| Image and resolved tag | Digest | Source |
| --- | --- | --- |
| `ghcr.io/misp/misp-docker/misp-core:v2.4.198` | `sha256:9d1208e64756f1ef2e2f64c9d746fd64e9d715f838fccbb4dab9b8043b85e64e` | [registry manifest](https://ghcr.io/v2/misp/misp-docker/misp-core/manifests/v2.4.198) |
| `ghcr.io/misp/misp-docker/misp-modules:v2.4.198` | `sha256:f346f82217db9aa40ac384352e98d21fb624a6c31412fa14b0cbf18630316d10` | [registry manifest](https://ghcr.io/v2/misp/misp-docker/misp-modules/manifests/v2.4.198) |
| `mariadb:10.11` | `sha256:aed943ea1f5904cc600bc1459fb25fe09b1a4cf76b6c1ef9a65af57a8b9f1738` | [registry manifest](https://registry-1.docker.io/v2/library/mariadb/manifests/10.11) |
| `redis:7-alpine` | `sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe` | [registry manifest](https://registry-1.docker.io/v2/library/redis/manifests/7-alpine) |
| `cassandra:4.1` | `sha256:f18f9030c121260759e4d3ccef9462c9ea4f8c53ee85e2164144eb5ee9d2814c` | [registry manifest](https://registry-1.docker.io/v2/library/cassandra/manifests/4.1) |
| `strangebee/thehive:5.4` | `sha256:ba3212a89be79de6ec8e6e66b84f3c0801c3b8d726aacc767ad6257030df7a13` | [registry manifest](https://registry-1.docker.io/v2/strangebee/thehive/manifests/5.4) |
| `thehiveproject/cortex:3.1.8` | `sha256:ae8b3d72eb5de785513bc33492d93278c32b79d9ff89401463c3a9c577e0bc0b` | [registry manifest](https://registry-1.docker.io/v2/thehiveproject/cortex/manifests/3.1.8) |
| `docker.elastic.co/elasticsearch/elasticsearch:7.17.20` | `sha256:a3501dfbeffdebf78b3f51fe22bfee917a7daae81fdfa202fdf21047097b8531` | [official registry URL](https://docker.elastic.co/v2/elasticsearch/elasticsearch/manifests/7.17.20); operator-supplied manifest-list digest, not independently verified in Cloud |

## Wazuh installer and agent

The operator supplied the checksum of
[`https://packages.wazuh.com/4.9/wazuh-install.sh`](https://packages.wazuh.com/4.9/wazuh-install.sh)
and reported that its `wazuh_version` is `4.9.2`.
SHA-256: `0cf8e370cdfdd8187af16bff2bd1fd09741c02eccc00c9458b6a814c7990decc`.
This value and version were obtained outside Cloud, not independently fetched or
verified here. The URL is mutable across 4.9.x patches. Deployment checks the
recorded SHA-256 before executing any installer command and fails closed with a
message naming expected Wazuh 4.9.2 if upstream bytes differ. Tests use harmless
fixtures, not the real installer. After verification, the script is moved beside
`config.yml` so the assistant retains its existing relative config/archive paths.

Zeek integration reads the manager pin from the Wazuh deploy script and installs
`wazuh-agent=4.9.2-1` from the [Wazuh APT repository](https://packages.wazuh.com/4.x/apt/).
It holds the package and verifies the agent connects. If an existing agent is
already installed at a different version, integration fails and reports both
versions.

## mcp-proxy

Use `mcp-proxy==0.15.0`, the `mcp_proxy-0.15.0-py3-none-any.whl` wheel from
[PyPI release metadata](https://pypi.org/pypi/mcp-proxy/0.15.0/json).
SHA-256: `615d6bce70e20beb26de5d3a9caa5ceca70148b6962cb88fb800866f83b00b7a`.
The release metadata points to the [upstream release](https://github.com/sparfenyuk/mcp-proxy/releases/tag/v0.15.0).
The downloaded wheel's hash was compared with PyPI's published digest; its metadata
identifies version 0.15.0, Python >=3.10, and platform tag `py3-none-any`.
This release requires `--host`/`--port`; the service command uses those options.
The deprecated `--sse-host`/`--sse-port` aliases are ineffective. Inspect the CLI
and smoke-test the actual SSE endpoint before updating.

Deployment downloads that exact wheel without dependencies, verifies it, and then
installs only the verified local wheel with pip. A mismatch writes failed state and
exits before pip installation. The distribution's pip is retained. Dependencies
resolved by pip and distro apt packages remain managed by their existing package
sources; this is not a transitive Python or apt lockfile. Already installed proxies
and running components retain the existing idempotent behavior; these pins govern
fresh installs.

## Updating pins

1. Read the official release notes and choose a version compatible with the
   component's runtime and configured entry point. Resolve the image tag through
   its registry, retain the manifest bytes, compute SHA-256 and compare the registry
   digest header. Confirm Linux amd64 support (and any additional target platform).
2. For mcp-proxy, retrieve the exact release JSON from PyPI, download the named
   wheel, compare its computed SHA-256 with PyPI, and inspect its metadata. Update
   the version and checksum together in the MCP deploy script.
3. For Wazuh, retain the 4.9 release line. Download the official installer over TLS,
   inspect its declared exact version, and compute its SHA-256 before updating the
   recorded version/checksum. A change to a mutable upstream URL fails closed until
   reviewed and pinned again.
4. Update this provenance note and the verification date. Run
   `tests/vendor/bats-core/bin/bats tests/unit/test_artifact_pins.bats` and
   `./scripts/verify`. The tests reject floating tags, missing image digests and
   unpinned pip installs, and exercise both checksum gates with harmless fixtures.
   A real deployment still needs a dedicated Proxmox test host; none was run here.
