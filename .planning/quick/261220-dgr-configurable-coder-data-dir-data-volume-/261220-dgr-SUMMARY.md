---
phase: quick-261220-dgr
plan: 01
subsystem: host-storage-config
tags: [compose, bash, data-volume, partitioning, docker-data-root, containerd]
requires: []
provides:
  - "CODER_DATA_DIR: configurable host data location for backups/, bbj-assets/ and the S3 staging dir"
  - "scripts/check-host.sh: read-only partition check (exit 0/1/2)"
  - "README section 'Partitioning a new host (separate data volume)'"
affects: [compose.yaml, scripts/backup.sh, scripts/restore.sh, scripts/backup-to-s3.sh, scripts/push-templates.sh, scripts/update-coder.sh, .env.example, README.md]
key-files:
  created: [scripts/check-host.sh]
  modified: [compose.yaml, scripts/backup.sh, scripts/restore.sh, scripts/backup-to-s3.sh, scripts/push-templates.sh, scripts/update-coder.sh, .env.example, README.md]
decisions:
  - "CODER_DATA_DIR never moves Postgres; the coder_pgdata named volume follows Docker data-root (avoids orphaning an existing DB)"
  - "Containerd root documented and checked alongside data-root (containerd image store ignores data-root)"
  - "/srv/coder recommended; /usr explicitly rejected in the README"
metrics:
  duration: "about 35 min"
  completed: 2026-12-20
status: complete
actuals:
  tokens: 35000
  tasks: 3
  commits: 4
plan_head_before: f07ecf1acddaaa8ed31c7db0f67a10c52d61142e
plan_head_after: e55f21465926568cb9cb7c97682888ccd3877537
---

# Phase quick-261220-dgr Plan 01: Configurable CODER_DATA_DIR / data volume Summary

CODER_DATA_DIR (default the repo root) now places `backups/`, `bbj-assets/` and the S3 staging dir on a separate data volume, check-host.sh verifies the layout, and a README section explains how to move Docker's storage to /srv/coder; with nothing set, behaviour is byte-identical to before.

## Commits

| Task | Hash | Subject |
|------|------|---------|
| 1 (tracer) | 16bd137 | feat(quick-261220-dgr): CODER_DATA_DIR for the BBj asset mount and backup.sh (tracer) |
| 2 | 797dbc3 | feat(quick-261220-dgr): CODER_DATA_DIR in restore, backup-to-s3, push-templates and .env.example |
| 3a | d6b755b | feat(quick-261220-dgr): check-host.sh partition check + warn-only call from update-coder.sh |
| 3b | e55f214 | docs(quick-261220-dgr): Partitioning a new host + CODER_DATA_DIR in README |

## Resolution contract as implemented

One block, marked `CODER_DATA_DIR resolution (keep identical in backup.sh, backup-to-s3.sh, check-host.sh)`:

- unset / empty / `.` / `./` gives DATA_DIR = repo root (default paths unchanged)
- `/` stays `/`; another absolute value has one trailing `/` removed
- relative value gives repo root + value (one leading `./` and one trailing `/` removed), matching how compose resolves bind sources
- `BACKUP_DIR="${DATA_DIR%/}/backups"`; bash 3.2 only (`case`, `${x%/}`, `${x#./}`)

Precedence: BBj assets = `BBJ_ASSETS_PATH`, then `CODER_DATA_DIR/bbj-assets`, then `./bbj-assets`. Backups and S3 lock = `CODER_DATA_DIR/backups`. S3 staging = `BACKUP_STAGING_DIR`, then `CODER_DATA_DIR/backups/s3-staging`. Postgres = `CODER_PG_DATA_DIR`, then the named volume (never derived from CODER_DATA_DIR). In check-host.sh the `--data-dir` argument replaces CODER_DATA_DIR before resolution.

## Verification results

- Task 1 gate: TRACER-PASS (compose render with all vars unset diffs empty against f07ecf1; `CODER_DATA_DIR=/srv/coder` renders `source: /srv/coder/bbj-assets` and Postgres stays `source: coder_pgdata`; BBJ_ASSETS_PATH wins; backup.sh under /bin/bash 3.2 with fake docker writes `<repo>/backups`, `$T/data/backups`, `<repo>/rel/backups`, and `.` is the default).
- Task 2 gate: EXPAND-PASS (shellcheck rc 0 on the 4 scripts; backup-to-s3 dry-run stages under `$T/data/backups/s3-staging`, `BACKUP_STAGING_DIR` still wins, unset still uses `<repo>/backups/s3-staging`, lock released, a `:` in CODER_DATA_DIR exits 2 before any docker call; `.env.example` still renders `<repo>/bbj-assets`).
- Task 3 gate: CHECKHOST-PASS (check-host.sh under /bin/bash 3.2: `--help` 0, unknown flag 2, missing dir ERROR/2, `/` WARN, `/usr` WARN "under /usr", fake data-root `/` WARN/1, fake data-root on another fs OK/0 with `CHECK_HOST_STATUS=ok`, real Docker Desktop exits 0 with INFO lines; `update-coder.sh --help` includes check-host and ends at the dashed line; all README count gates met).
- Final: shellcheck rc 0 over all 6 scripts, `bash -n` clean, compose render byte-identical to f07ecf1 with vars unset, `git diff f07ecf1 -- templates` empty, compose `image:` line unchanged, no stray files.
- Extra temp-tree checks (not in the plan): push-templates.sh copy with a fake `coder` shim: default (folder missing) warns and continues, `CODER_DATA_DIR=data` stages the Dockerfile into `data/bbj-assets`, an unwritable folder warns and exits 0. update-coder.sh copy with a check-host stub exiting 2 under `--dry-run`: prints the WARN and carries on, exit 0.

## Deviations from Plan

None - plan executed as written. Notes:

- **push-templates.sh behaviour change (as planned):** a host that sets neither `BBJ_ASSETS_PATH` nor `CODER_DATA_DIR` now stages into `./bbj-assets` (what compose mounts) instead of skipping with a warning. Hosts with `BBJ_ASSETS_PATH` set (every `.env` copied from the old example) are unchanged. An unwritable asset folder or a failed `cp` is now warn-and-continue instead of aborting under `set -e`.
- **Pre-existing shellcheck fixes in backup-to-s3.sh (as planned):** SC2319 got a targeted disable with a reason (the `[[ =~ ]]` status is intentional), the unused `FINAL_STATUS` assignment was removed, and the unused `base` local was dropped. No behaviour change.
- **Containerd root addition (research-derived):** README step 2 and check-host.sh Check C cover containerd's `root`, because with the containerd image store (default on fresh Docker Engine 29+) `data-root` does not move images and layers.
- **.env.example:** `BBJ_ASSETS_PATH=./bbj-assets` is now commented out (default derives from CODER_DATA_DIR); the stale combinations.json sentences were dropped.
- **Plan-ledger timing:** the per-plan commit ledger file was written right after the tracer commit with the plan base (f07ecf1) rather than before it; the measured count is 4 commits.
- **Test hygiene:** `.env` was never read or sourced; every runtime test ran a script copy in a `mktemp -d` tree (fake docker/coder shims), and the temp dirs were removed. check-host.sh was deliberately not run in the real tree because it sources `.env`.

## Known Stubs

None.

## Threat Flags

None. check-host.sh is read-only (df, docker info, a read of /etc/containerd/config.toml); no new network endpoints or trust boundaries.

## Live gate left for the operator

On a real Linux host: run `./scripts/check-host.sh` before and after setting up /srv/coder (expect WARN lines for data-root / containerd root on `/` before, OK after). Follow the README migration steps on a non-critical host first. update-coder.sh, push-templates.sh and the real backup scripts were not run against a live stack.

## Self-Check: PASSED

- scripts/check-host.sh: FOUND (mode 100755)
- Commits 16bd137, 797dbc3, d6b755b, e55f214: FOUND in history (4 commits since f07ecf1)
