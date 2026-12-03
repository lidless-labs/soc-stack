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
#    https://github.com/solomonneas/soc-stack/settings/actions/runners/new
#    (Token expires in 1 hour; generate just before running setup.)

# 2. Clone the repo if not already present
git clone https://github.com/solomonneas/soc-stack.git /root/soc-stack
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
- Installs a reaper for CI-tagged LXCs whose configurations are older than 90 minutes

Update existing runners by rerunning the bootstrap from the root-maintained host checkout before dispatching the updated workflow. The workflow's checked-out commit must match HEAD in that host checkout. The wrapper takes an archive of the approved commit for each run, and teardown removes it after cleanup succeeds.

Boot and teardown use the GitHub run ID, attempt, and target to find the same run on the host. If running the helpers locally, invoke both as the same user on the same machine from the same checkout. Run one local pair per checkout and target at a time.

## Verify the runner is online

```bash
gh api repos/solomonneas/soc-stack/actions/runners --jq '.runners[] | {name, status, labels: [.labels[].name]}'
```

Expect to see one runner named `soc-stack-<hostname>` with `status: "online"` and the three labels.

## Replacing the runner token

Tokens are one-shot. If you need to re-register (e.g., after wiping the LXC):

```bash
# Inside the runner LXC:
cd /home/runner/actions-runner
sudo -u runner ./svc.sh stop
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

For a failed teardown, retry the teardown helper with the original run ID, attempt, and target. Its VMID ledger stays on the host until cleanup succeeds.
