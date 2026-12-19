---
phase: quick-261219-p0b
plan: 01
subsystem: workspace-templates
tags: [coder, claude-code, terraform, race-condition, pre_install_script]
requires: []
provides:
  - "claude-code module installer gated on the ~/.claude symlink in all 9 templates"
affects: [templates/*/main.tf, coder-bbj-private bbj-base, template-dev]
key-files:
  modified:
    - templates/docker/main.tf
    - templates/bbj-services/main.tf
    - templates/coderscaffold/main.tf
    - templates/flutter/main.tf
    - templates/java-fullstack/main.tf
    - templates/python-ai/main.tf
    - templates/research/main.tf
    - /Users/beff/coder-bbj-private/modules/bbj-base/main.tf
    - /Users/beff/coder-bbj-private/templates/template-dev/main.tf
decisions:
  - "Gate via module pre_install_script (local.claude_pre_install_gate), not by disabling the module installer; valid on 5.2.0 and 5.5.3"
  - "Gate cap 240s, always exit 0, to stay under the 5m coder exp sync start timeout"
status: complete
commits: 2
plan_head_before: 491d09d5afeaee7ea9f976fee37c99c9ed6911da
plan_head_after: 9dc72c5b6d0d77f27a2b57e6c9137b006ef59d37
actuals:
  tokens: 20000
  tasks: 3
  commits: 2
metrics:
  duration: ~12min
  completed: 2026-12-19
---

# Phase quick-261219-p0b Plan 01: Claude Code install race gate Summary

Every `module "claude-code"` now passes `pre_install_script = local.claude_pre_install_gate`, a 240s-capped, always-exit-0 poll that holds the official installer until `~/.claude` is the startup_script's symlink into the shared volume, which removes the fresh-workspace "Checksum verification failed" / "claude: command not found" race.

## Commits

| Task | Repo | Commit | Files |
| ---- | ---- | ------ | ----- |
| 1 (tracer) | /Users/beff/coder | 41260d3 | templates/docker/main.tf |
| 2 | /Users/beff/coder | 9dc72c5 | bbj-services, coderscaffold, flutter, java-fullstack, python-ai, research main.tf |
| 3 | /Users/beff/coder-bbj-private | 9927b5c (local only, NOT pushed; now 2 ahead of upstream) | modules/bbj-base/main.tf, templates/template-dev/main.tf |

The gitignored staged copies `templates/bbj-dev/modules/bbj-base/main.tf` and `templates/bbj-ls-dev/modules/bbj-base/main.tf` were refreshed with `cp` (byte-identical to canonical, not committed). Only 3 bbj-base main.tf copies exist, as the plan predicted.

## Verification

- Harness RED baseline at HEAD: `GATE-FAIL: gate local missing or shebang not on line 1`.
- Harness GATE-PASS (codercom/enterprise-base:ubuntu, user coder, each file's REAL startup_script symlink block) for all 9 files: fresh (gate holds, then releases, download lands on shared volume), restart (immediate pass), upgrade (migrate + symlink), timeout (WARN, exit 0).
- 7 public templates: `fmt -check` and `validate` pass (hashicorp/terraform:1.9); gate region byte-identical to docker's; startup_script heredocs byte-identical to 491d09d; no added `${`; templates/ clean after commit.
- Private: `fmt -check -recursive` pass; scratch `init -backend=false` + `validate` pass for template-dev, bbj-dev, bbj-ls-dev; startup_scripts identical to efad78d; PRIVATE-PASS.
- `install_claude_code = true` and `version = "5.2.0"` unchanged everywhere; no startup_script, PATH, Dockerfile, README or self-test changes.

## Deviations from Plan

- The harness and the verify scripts live in the session scratchpad (`/private/tmp/claude-501/s/005119098494/scratchpad/`) rather than `${TMPDIR}`, per the orchestrator's constraint. Same content, same checks.
- The [REUSABLE] step 5 wording in docker and coderscaffold was wrapped across 4 comment lines (same text) instead of one long line.
- Edits were applied with a small Python script (scratchpad `apply.py`) so all 9 files received an identical gate; results reviewed via git diff.

None otherwise - plan executed as written.

## Known Stubs

None.

## Threat Flags

None.

## Operator follow-up (not done, by design)

`scripts/push-templates.sh` was NOT run in either repo and nothing was pushed. Live gate: push templates, then create a brand-new workspace from one public and one BBj template and confirm the "Claude Code: Pre-Install Script" step completes, `claude --version` works, and `readlink ~/.claude` shows `/home/coder/.claude-shared/dot-claude`. Re-check the coder-utils 0.0.3 wrapper (gate cap vs 5m sync timeout) when bumping claude-code to 5.5.3.

## Self-Check: PASSED

All 9 modified files exist; commits 41260d3, 9dc72c5 (coder) and 9927b5c (private) are on their branches.
