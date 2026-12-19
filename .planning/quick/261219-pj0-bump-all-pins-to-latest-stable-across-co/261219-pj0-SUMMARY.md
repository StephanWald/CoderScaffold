---
phase: quick-261219-pj0
plan: 01
subsystem: infra
tags: [coder, terraform, docker, version-bump]
requires: []
provides:
  - Coder server default v2.39.7 with CODER_AI_GATEWAY_ENABLED pinned false
  - All public and private templates on coder/coder ~> 2.20, kreuzwerker/docker ~> 4.7, claude-code 5.5.3, code-server 1.6.0
  - Regenerated three-platform lockfiles for the 7 public templates
  - Python 3.14 default in python-ai and research
affects: [compose.yaml, templates, scripts, README.md, CLAUDE.md]
key-files:
  modified:
    - compose.yaml
    - .env.example
    - templates/*/main.tf
    - templates/*/Dockerfile
    - templates/*/.terraform.lock.hcl
    - scripts/update-coder.sh
    - scripts/push-templates.sh
    - README.md
    - CLAUDE.md
    - .planning/research/STACK.md
decisions:
  - Postgres stays on 17 (user decision, no major upgrade)
  - CODER_AI_GATEWAY_ENABLED pinned false in compose to keep pre-v2.34 behaviour
status: complete
commits: 3
plan_head_before: 6323906e4a9902b990bd7b566283df9f103d76a0
plan_head_after: a7c73f403f72699e4ddb1cc0684933a1f08765bc
actuals:
  tokens: 70000
  tasks: 3
  commits: 3
completed: 2026-12-19
---

# Phase quick-261219-pj0 Plan 01: Bump all pins to latest stable Summary

Coder server v2.39.7 (stable) plus current providers, registry modules, Codex, herdr-core and tool pins across all public and private templates, with regenerated lockfiles and a v2.33 to v2.39 upgrade note; Postgres stays on 17.

## Commits

Public repo /Users/beff/coder (3 commits, not pushed):
- `0e37699` chore: Coder server v2.39.7, AI Gateway pin, docker template pins and lockfile (tracer)
- `474f62f` chore: providers, modules, Codex, hc and Python 3.14 default across the other 6 templates (lockfiles regenerated)
- `a7c73f4` docs: README upgrade note, CLAUDE.md, scripts, and .planning/research/STACK.md

Private repo /Users/beff/coder-bbj-private (1 commit, not pushed):
- `a36082e` chore: bbj-base, bbj-dev, bbj-ls-dev, template-dev pins

## Gate outputs

- Task 1 verify (run against the working tree before the commit; the final commit-subject grep was covered by the Task 2 gate): all five stages printed A through E, i.e. compose config resolves `ghcr.io/coder/coder:v2.39.7|false|postgres:17`, modules.json shows claude-code 5.5.3 / coder_utils 0.0.3 / code-server 1.6.0 / jetbrains-gateway 1.2.6, the coder-utils pre_install sync wiring is intact, startup_script and p0b gate are byte-identical to 6323906, and fmt/validate pass on terraform 1.17.3.
- Task 2 verify: `EXPAND-PASS` (all 7 templates fmt + validate on 1.17.3, uv installs Python 3.14 in codercom/enterprise-base:ubuntu, README, CLAUDE.md at 261 lines, scripts `bash -n`).
- Task 3 verify: `PRIVATE-PASS` after the commit (staged copies byte-identical to canonical bbj-base, fmt -check -recursive, scratch init/validate for template-dev, bbj-dev, bbj-ls-dev, artifact URLs reachable, ahead count 3, tree clean except `?? .idea/`).

## Deviations from Plan

### Orchestrator addendum applied

**1. [Addendum] .planning/research/STACK.md updated in the Task 2 docs commit**
- Updated current-pin mentions (Coder v2.39.7, `~> 2.20`, `~> 4.7`, code-server 1.6.0, claude-code 5.5.3, module-version table rows, Tasks/coder_ai_task notes) so a CLAUDE.md regeneration does not revert them.
- Left historical statements alone: the claude-code variable inventory header (noted as 5.2.0 with 5.5.3 only adding optional inputs), the "provider 2.18" attribute heading, and the v1.1 scoping row about Tasks being out of scope.
- Note: the existing STACK.md is the v1.1 additions research doc and is not a line-for-line source of the CLAUDE.md stack tables, so a regeneration would not reproduce those tables from it regardless.

### Auto-fixed Issues

None. The plan executed as written. The `git.allow_default_branch_commits: true` setting in `.planning/config.json` permits committing on `main`, and I relied on it.

## Auth gates

None.

## Known Stubs

None.

## Threat Flags

None.

## Operator follow-up (not done here)

1. `./scripts/update-coder.sh v2.39.7` (backs up first), then `./scripts/push-templates.sh` in the public repo and the private repo.
2. Start a fresh python-ai workspace on the 3.14 default plus one other public template. Confirm `python --version` is 3.14.x, `codex --version` is 0.179.0, `hc --version` contains 0.1.23, `claude --version` works, and the "Claude Code: Pre-Install Script" step completes.
3. Private: rebuild one bbj-dev, bbj-ls-dev and template-dev workspace. Confirm Ant 1.10.18, ext-test code-server 4.151.0, Terraform 1.17.3 and coder 2.39.7.

## Self-Check: PASSED

Commits 0e37699, 474f62f, a7c73f4 (public) and a36082e (private) exist; `git rev-list --count 6323906..HEAD` is 3; neither repo was pushed; no scripts were run; `.env` was not touched.
