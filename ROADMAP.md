# Roadmap

GitHub issues are the source of truth for filed work. This file lists what is
active, what is next, and what stays deferred so README claims and open issues
stay aligned. Completed and abandoned items live in
[docs/roadmap-archive.md](docs/roadmap-archive.md).

## Active

Correctness and reliability bugs queued for the next fix slice:

- [#9](https://github.com/lidless-labs/soc-stack/issues/9) integration assertions cannot authenticate against the redacted result JSON
- [#11](https://github.com/lidless-labs/soc-stack/issues/11) honor explicitly supplied default-valued manifest overrides

## Next

Enhancement backlog and smaller chores sized for single implementation slices:

- [#8](https://github.com/lidless-labs/soc-stack/issues/8) checksum-verified release downloads for the remote installer (pinned installs and org links shipped in PR #58)
- [#55](https://github.com/lidless-labs/soc-stack/issues/55) per-run identity for integration teardown (ephemeral runners)

## Deferred

Large or cross-cutting work. Open or extend a GitHub issue before starting:

- [#13](https://github.com/lidless-labs/soc-stack/issues/13) make MCP verification end-to-end (active units, authenticated SSE, real log transport)
- OpenCTI component (deferred to v2 per design spec; no issue filed)
- Multi-host / multi-node Proxmox deployment (README states out of scope today; no issue filed)
- Ansible or Terraform rewrite of the installer (README teaser; no issue filed)

Permanent product boundaries — not roadmap items:

- Not a hardened production SOC (see [SECURITY.md](SECURITY.md))
- Not security-efficacy testing (verify services integrate, not that detections catch threats)
- Not an auto-updater for running components in place
