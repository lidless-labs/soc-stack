# Worker context

## Build and checks

There is no compile step. The project is Bash plus JSONC component manifests. Run `./scripts/verify` from the repository root for the unit suite, warning-level ShellCheck, and manifest checks. It initializes the Bats test submodules when they are missing. After initialization, `./tests/unit/run.sh` runs only the Bats unit suite. The tests use mocked Proxmox commands and do not deploy containers.

## Layout

- `scripts/install.sh` is the installer and orchestrator. Root `install.sh` is its entry point.
- `scripts/lib/` holds shared shell modules.
- `scripts/components/<name>/` holds each component's manifest and lifecycle scripts. Keep component behavior behind that interface.
- `tests/unit/` contains Bats tests. `tests/integration/` targets a dedicated test host.
- `docs/adding-a-component.md` describes the component contract.

## Traps

- The Bats submodules under `tests/vendor/` are required. The verify script initializes them when absent.
- Captured test output uses Bats' TAP formatter. Do not change it to the interactive formatter.
- Installer state makes reruns skip deployed components unless `--force` is supplied. Preserve the documented exit codes and integration failure behavior.
- Installer output can contain credentials or bearer tokens. Do not print, log, or commit generated secret files or real configuration values.
- Never run deploy, integration, or destroy scripts against a production host. Integration tests can remove containers and require a dedicated test host. Use the dry-run path for safe installer checks.
