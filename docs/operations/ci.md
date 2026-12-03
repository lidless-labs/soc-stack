<!-- content-guard: allow infrastructure/root-path file -->
<!-- content-guard: allow pii/home-path file -->
# CI setup

soc-stack's CI runs in four layers:

| Layer | Where | Trigger | Catches |
|---|---|---|---|
| Shellcheck | GitHub Actions (ubuntu-latest) | pushes to main, release tags and PRs (skipped for docs-only changes); also gates manual integration runs | syntax, unquoted vars, missing `set -euo pipefail` |
| Bats unit tests (mocked `pct`/`qm`/`docker`) | GitHub Actions (ubuntu-latest) | pushes to main, release tags and PRs (skipped for docs-only changes); also gates manual integration runs | shared lib logic, state machine, JSON schemas |
| Component manifest validation | GitHub Actions (ubuntu-latest) | pushes to main, release tags and PRs (skipped for docs-only changes); also gates manual integration runs | every component manifest parses as JSON |
| Integration tests on real LXCs | Self-hosted runner LXC on a test Proxmox host | manual `workflow_dispatch` only | end-to-end |

## Action pins and updates

CI grants every job only `contents: read` and pins each external action to a full commit SHA with its release tag in a trailing comment. Dependabot checks the GitHub Actions ecosystem weekly and proposes updates to these pins. Before merging an update, resolve the tag in the action's upstream repository, peel annotated tags to their commit, confirm the SHA and version comment match, and run `./scripts/verify` and `actionlint`. Hosted checks must pass; self-hosted integration jobs remain manual (`workflow_dispatch`) only.

## First-time runner setup

On the Proxmox test host, as root:

```bash
# 1. Get a runner registration token from the GitHub UI:
#    https://github.com/lidless-labs/soc-stack/settings/actions/runners/new
#    (Token expires in 1 hour; generate just before running setup.)

# 2. Clone the repo if not already present
git clone https://github.com/lidless-labs/soc-stack.git /root/soc-stack
cd /root/soc-stack

# 3. Run the bootstrap
export GITHUB_RUNNER_TOKEN=<token-from-step-1>
sudo -E bash tools/setup-ci-runner.sh
```

Effect:
- Creates LXC `gh-runner-soc-stack` (VMID 119 by default; override with `RUNNER_VMID=N`)
- Generates an SSH key inside the LXC and authorizes it for a new `gh-runner` user on the Proxmox host
- Grants `gh-runner` sudo access to the installed, root-owned CI wrapper
- Installs github-actions-runner inside the LXC and registers it with labels `[self-hosted, soc-stack, proxmox]`
- Installs a reaper for LXCs with matching CI creation records and configurations older than 90 minutes

### Trust boundary

The runner is persistent, not ephemeral, and every job runs as the same `gh-runner` account. The CI wrapper therefore trusts the whole account, not a single job:

- The wrapper allows one integration run at a time and records it as the active run.
- Teardown only accepts the run key and target of that active run, so it cannot select an older or unrelated workspace.
- The run key is not a secret. Any process running as `gh-runner` can tear down the active run's CI guests. The reaper and teardown never touch guests without a CI creation record.
- Integration jobs start only from `workflow_dispatch`, which requires write access to the repository. Pull requests, including forks, never run on this runner.

Per-job isolation needs a separate identity per run, such as ephemeral runners.

## Update an existing runner

Finish any active integration run before updating the root-maintained host checkout. To move an existing runner's public key into the root-controlled SSH authorization store, run on the test host as root:

```bash
bash tools/setup-ci-runner.sh --authorize-ssh
```

Use the runner's configured `RUNNER_VMID` if it differs from the default. The command validates the effective SSH configuration before reloading SSH. Check that the runner can still connect after the reload.

Install or refresh the wrapper, sudoers policy, and reaper separately:

```bash
bash tools/setup-ci-runner.sh --upgrade-wrapper
```

Both update modes work without a registration token. The wrapper upgrade does not provision SSH or run commands in the runner LXC. Before dispatching CI, use Proxmox VE 9.3 or later for LXC creation metadata and check that the workflow commit matches HEAD in the root-maintained host checkout. The wrapper archives that commit for the run and teardown removes the checkout after cleanup succeeds.

The host allows one active integration run at a time. Boot records the GitHub run ID, attempt, and target, and teardown requires a match. Successful teardown clears the active run so the next boot can start. If running the helpers locally, invoke both as the same user on the same machine from the same checkout.

## Verify the runner is online

```bash
gh api repos/lidless-labs/soc-stack/actions/runners --jq '.runners[] | {name, status, labels: [.labels[].name]}'
```

Expect to see one runner named `soc-stack-<hostname>` with `status: "online"` and the three labels.

## Replacing the runner token

Tokens are one-shot. If you need to re-register (e.g., after wiping the LXC):

```bash
# Inside a newly bootstrapped runner LXC:
cd /home/runner/actions-runner
sudo systemctl stop soc-stack-runner.service
sudo -u runner ./config.sh remove --token <removal-token-from-github-ui>
# Then re-run setup-ci-runner.sh on the Proxmox host with a new registration token.
```

## Resource budget

- Runner LXC: 4 GB RAM, 30 GB disk, 2 cores
- Test LXCs (peak): ~12 GB RAM across all 6 components at `--preset minimal`
- Total CI footprint at peak: ~16 GB RAM, ~150 GB disk

For a 32 GB host, this fits as long as no more than one test run is active. The CI workflow uses a `concurrency` group `soc-stack-integration` to enforce serial execution across PRs.

## Manual reap

Run the installed reaper as root to apply the same age and ownership checks as cron.

```bash
/usr/local/bin/soc-stack-test-reaper.sh
```

For a failed teardown, retry the teardown helper with the original run ID, attempt, and target. The host keeps the active run and its VMID ledger until cleanup succeeds.
