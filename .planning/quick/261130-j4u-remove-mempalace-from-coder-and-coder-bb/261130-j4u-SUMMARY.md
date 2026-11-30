---
phase: quick-261130-j4u
plan: 01
subsystem: workspace-templates
tags: [mempalace, decommission, templates, cleanup]
status: complete
requires: []
provides:
  - "MemPalace removed from all workspace images, startup scripts, self-test, devcontainer, docs, GSD config"
  - "Self-cleaning decommission snippet for existing workspaces"
affects: [templates, scripts, private-bbj-repo]
key-files:
  modified:
    - templates/*/Dockerfile
    - templates/*/main.tf
    - templates/{flutter,python-ai,research}/README.md
    - README.md
    - scripts/claude-share-selftest.sh
    - .devcontainer/devcontainer.json
    - .planning/config.json
    - /Users/beff/coder-bbj-private/modules/bbj-base/main.tf
    - /Users/beff/coder-bbj-private/templates/{bbj-dev,bbj-ls-dev,template-dev}
    - /Users/beff/coder-bbj-private/scripts/claude-share-selftest.sh
decisions:
  - "docker template also gets the decommission snippet (shares the per-owner Claude volume)"
  - "tmux kept via a dedicated apt layer in research, python-ai, java-fullstack"
metrics:
  tasks: 3
  commits: 2
  plan_head_before: c6fd0809866bed24252e1e2279190339ec06218c
  plan_head_after: fa0e4bf (coder); private repo efad78d (separate repo, 1 commit, base 7a7d487)
actuals:
  tasks: 3
  commits: 3
---

# Quick 261130-j4u: Remove MemPalace from coder and coder-bbj-private

MemPalace is removed from both repos; every public `main.tf` and the private `bbj-base` module now carry a decommission snippet that deletes the stale `mcpServers.mempalace` entry from the shared `~/.claude.json` and the dangling `~/.mempalace` symlink, without ever deleting palace data.

## Commits

| Repo | Hash | Scope |
|------|------|-------|
| /Users/beff/coder | 90cc6f6 | Task 1 (tracer): flutter template |
| /Users/beff/coder | fa0e4bf | Task 2: other 6 templates, README, self-test, devcontainer, config flag (18 files) |
| /Users/beff/coder-bbj-private | efad78d | Task 3: bbj-base module, bbj-dev, bbj-ls-dev, template-dev, self-test (local only, NOT pushed, 1 ahead of origin/main) |

## What changed

- 9 Dockerfiles (7 public + bbj-dev + bbj-ls-dev): MemPalace venv/pip layer removed; python3 + python3-venv apt packages dropped. research, python-ai, java-fullstack get a dedicated tmux apt layer in the same position.
- startup_scripts: MCP registration replaced by the decommission snippet; relocate, init and GSD-enable blocks deleted. docker template gets the snippet inserted before the GSD block.
- `claude-share-selftest.sh`: mempalace probe and mode removed; both repo copies byte-identical.
- `.devcontainer/devcontainer.json`: postCreateCommand installs only shellcheck.
- `.planning/config.json`: `mempalace.enabled=false`, all 9 keys kept.
- Private staged copies `templates/{bbj-dev,bbj-ls-dev}/modules/bbj-base` (gitignored) refreshed by copy from the canonical module.

## Verification

- Task 1: TRACER-PASS (snippet removes entry, keeps other keys, removes symlink, keeps palace data, read-only re-run silent, corrupt JSON untouched).
- Task 2: EXPAND-PASS (snippet smoke test in all 7 public main.tf).
- Task 3 gates and smoke test passed on the private module.
- Final two-repo grep sweep (excluding .git, .planning, .idea, data, bbj-assets, settings.local.json): exactly 10 files, all `main.tf` (7 public, canonical bbj-base module, 2 staged copies), each with zero mentions outside the snippet region and `delete s.mempalace` present.
- terraform and Docker daemon unavailable, so `terraform fmt` and `docker build --check` were not run.

## Deviations from Plan

None - plan executed as written. Commit trailer uses `Co-Authored-By: Claude Opus 5.5` as specified by the plan/orchestrator constraints.

## Known Stubs

None.

## Operator live gate (pending)

Run `./scripts/push-templates.sh` in both repos, rebuild one public and one BBj workspace; confirm `claude mcp list` shows no mempalace, `~/.mempalace` is gone, `~/.claude-shared/mempalace` data remains, and `claude-share-selftest all` exits 0.

## Self-Check: PASSED

All three commits verified present; all edited files exist.
