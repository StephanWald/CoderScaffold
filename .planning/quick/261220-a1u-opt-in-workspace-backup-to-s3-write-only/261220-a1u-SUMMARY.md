---
phase: quick-261220-a1u
plan: 01
subsystem: backup
tags: [backup, s3, age, object-lock, wip-autosave, coder-templates, terraform]
requires: []
provides:
  - scripts/backup-to-s3.sh (host-side opt-in encrypted write-only S3 backup)
  - scripts/wip-autosave.sh (canonical WIP auto-push script)
  - backup_home / wip_autosave toggles in all 9 template entry points
affects: [README.md, .env.example, templates/*, coder-bbj-private]
tech-stack:
  added: [age (in a local alpine tools image), amazon/aws-cli 2.44.5 (container)]
  patterns: [manifest-last run folder, marker file instead of volume label, temporary GIT_INDEX_FILE snapshot]
key-files:
  created:
    - scripts/backup-to-s3.sh
    - scripts/wip-autosave.sh
    - templates/*/wip-autosave.sh (7 copies)
    - /Users/beff/coder-bbj-private/modules/bbj-base/wip-autosave.sh
    - /Users/beff/coder-bbj-private/templates/template-dev/wip-autosave.sh
  modified:
    - .env.example
    - README.md
    - templates/*/main.tf (7)
    - /Users/beff/coder-bbj-private/modules/bbj-base/main.tf
    - /Users/beff/coder-bbj-private/modules/bbj-base/variables.tf
    - /Users/beff/coder-bbj-private/templates/bbj-dev/main.tf
    - /Users/beff/coder-bbj-private/templates/bbj-ls-dev/main.tf
    - /Users/beff/coder-bbj-private/templates/template-dev/main.tf
    - /Users/beff/coder-bbj-private/README.md
decisions:
  - "Multipart uploads use aws s3 cp --no-overwrite: the MinIO trace showed only NewMultipartUpload/PutObjectPart/CompleteMultipartUpload (+Abort on a 412), no list/head/get"
  - "The default volume-name regex lives in a variable: a closing brace inside ${VAR:-...} ends the expansion early and silently broke workspace detection"
  - "WIP snapshot index is seeded from a read-only copy of the real index (keeps stat data), and secret or oversize paths that are STAGED in that copy are reset to their HEAD state before git add, so a staged .env cannot leak into a snapshot"
  - "Test age keys from alpine's age 1.4.0 are hybrid age1pq1... recipients (about 2000 chars); the script accepts them (regex age1[0-9a-z]+)"
metrics:
  duration: "about 20 min"
  completed: "2026-12-20"
status: complete
commits: 4
plan_head_before: 978e544
plan_head_after: 682b8a9
actuals:
  tokens: 62000
  tasks: 3
  commits: 4
---

# Phase quick-261220-a1u Plan 01: Opt-in workspace backup to S3 (write-only) Summary

Host script `scripts/backup-to-s3.sh` uploads the Coder DB plus opted-in home volumes, age-encrypted, as one per-run S3 folder with the manifest uploaded last, through a credential that can only put objects. Every template (9 entry points across both repos) gained `backup_home` and `wip_autosave` toggles, and a WIP auto-save pushes unpushed Git work to `refs/wip/...` every 8h and on stop.

## Commits

`commits: 4` counts public (`978e544..HEAD` = 3) plus private (1). Measured with `git rev-list --count`. Nothing was pushed in either repo.

| Repo | Hash | Message |
|------|------|---------|
| /Users/beff/coder | 9e14309 | feat(quick-261220-a1u): opt-in write-only S3 backup with age encryption (host script + docs) |
| /Users/beff/coder | bfbe83e | feat(quick-261220-a1u): WIP auto-save + backup toggle in docker template (tracer) |
| /Users/beff/coder | 682b8a9 | feat(quick-261220-a1u): WIP auto-save + backup toggle in remaining public templates |
| /Users/beff/coder-bbj-private | 012dfb4 | feat: opt-in home backup marker + WIP auto-save (bbj-base, bbj-dev, bbj-ls-dev, template-dev) |

## Task results

1. **Task 1 (tracer), TRACER-PASS.** `backup-e2e.sh` printed `BACKUP-E2E-PASS` (assertions A to E), run 4 times, last one inside the task's own verify command. shellcheck v0.12.0 clean, no non-comment read/list/delete S3 calls in the script.
2. **Task 2, EXPAND-GATES-PASS.** `wip-e2e.sh` printed `WIP-E2E-PASS`; 7/7 templates pass the cmp, snippet, startup_script-diff (0 removed, exactly 12 added vs 978e544), p0b gate, `fmt -check`, `init`, `validate` gates.
3. **Task 3, PRIVATE-GATES-PASS.** Module/template-dev copies identical to canonical, staged module copies `diff -r` clean, `fmt -check -recursive` clean, `init` + `validate` pass for template-dev, bbj-dev, bbj-ls-dev in scratch copies. Exactly 1 commit ahead of upstream; status shows only `?? .idea/`.

## Upload commands chosen and the MinIO trace result

- Single file (<= `BACKUP_SINGLE_PUT_MAX_BYTES`, default 5 GiB): `aws s3api put-object --body ... --checksum-algorithm SHA256 --if-none-match '*'`.
- Larger file: `aws s3 cp --only-show-errors --checksum-algorithm SHA256 --no-overwrite`.
- Server-side trace (MinIO `RELEASE.2025-09-07T16-13-09Z`, Object Lock bucket, README's own writer policy loaded verbatim) for a happy run with 2 small files, 1 multipart file and the manifest: `{s3.PutObject: 3, s3.NewMultipartUpload: 1, s3.PutObjectPart: 3, s3.CompleteMultipartUpload: 1}`. The last PutObject is `manifest.json`.
- With the writer key: `ls`, `list-objects-v2`, `get-object`, `head-object`, `delete-object` and a put outside `HOST_ID/` were all denied (AccessDenied / 403).
- **No-overwrite flag:** the pinned CLI (2.44.5) offers `s3 cp --no-overwrite`. A separate MinIO trace experiment showed it adds no list/head/get calls. On an existing key the second upload does all parts, then `CompleteMultipartUpload` returns 412 and the CLI issues `AbortMultipartUpload`, and the CLI exits 0 (silent skip). A key collision can only happen for a reused run id, and the manifest `put-object` (If-None-Match) would then fail with exit 3. The flag is therefore enabled and documented. This was verified against MinIO only, not real AWS.

## Deviations from Plan

### Auto-fixed Issues

**1. [Rule 1 - Bug] Default volume regex truncated by `${VAR:-...}`**
- **Found during:** Task 1 e2e run 1 (workspace volumes were never archived)
- **Issue:** `${BACKUP_VOLUME_NAME_REGEX:-^coder-...{12}-home\$}` ends at the first `}` of `{8}`, so the regex was garbage.
- **Fix:** default kept in `DEFAULT_VOLUME_RE='...'`, then `${BACKUP_VOLUME_NAME_REGEX:-${DEFAULT_VOLUME_RE}}`.
- **Files modified:** scripts/backup-to-s3.sh
- **Commit:** 9e14309

**2. [Rule 2 - Missing critical functionality] Staged secrets could leak into a WIP snapshot**
- **Found during:** Task 2 design (the plan seeds the temp index from a copy of the real index)
- **Issue:** A secret-pattern or oversized file already STAGED in the real index would ride along in the copied index, because `git add` exclude pathspecs do not remove existing index entries.
- **Fix:** excluded paths are put back to their HEAD state in the temporary index (or removed if not in HEAD) before `git add -A`; the e2e scenario stages `.env.staged` and an 11 MB `staged-big.bin` and asserts both are absent. Untracked nested repositories are excluded too (no gitlink noise).
- **Files modified:** scripts/wip-autosave.sh
- **Commit:** bfbe83e

**3. [Rule 3 - Blocking] README `<!-- a1u:... -->` heading text**
- The plan says `## Backup &amp; restore`; the README heading is the plain `## Backup & restore`. Edited the real text; no content effect.

**4. [Rule 1 - Bug, harness only] Leaked MinIO anonymous volumes**
- The harness removed the trace container without `-v`, leaving 5 anonymous `/data` volumes. They were identified by creation time (all 2026-12-20, no container attached) and removed; the harness now uses `rm -f -v`.

No other deviations. All Terraform edits use the plan's four canonical snippets verbatim.

## Notes for the operator

- **Commits were made on `main`** in both repos, as the task instructions and the plan direct (local only, nothing pushed). The default-branch commit guard in the executor protocol would normally refuse this.
- Test age keys produced by alpine's `age-keygen` (age 1.4.0) are hybrid `age1pq1...` keys of about 2000 characters. They work with the script and are embedded in `manifest.json` as recipients. An older `age-keygen` produces classic short keys; both are accepted.
- The `.planning` docs were not committed (orchestrator handles them). ROADMAP.md was not touched.

## Operator live-gate list

1. **Real AWS AccessDenied check.** After the AWS setup in the README: `scripts/backup-to-s3.sh --dry-run`, then a real run. With the writer key try to list the prefix and download `manifest.json` (both must be AccessDenied on real AWS), and test the optional bucket policy and the no-overwrite statement against the multipart path (only verified on MinIO). With the restore-admin identity, download one run and decrypt `db.dump.age` with the offline key.
2. **GitHub / GitLab accept `refs/wip/*`.** After pushing templates: dirty a repo in a workspace, stop it, check `git ls-remote origin 'refs/wip/*'`.
3. **Toggle visibility.** Create form shows `backup_home` (off) and `wip_autosave` (on) in all 9 entry points, incl. bbj-dev and bbj-ls-dev through the module.
4. **Stop-time WIP push.** With `destroy_grace_seconds = 120` the "WIP auto-save" script log shows PUSHED during a stop; confirm stops still finish in reasonable time. Toggle backup on, restart, check `ls -la ~/.coder-backup`.
5. Push templates from the operator side (`scripts/push-templates.sh`), including the private repo (never push that repo publicly).

## Known Stubs

None.

## Threat Flags

None beyond the plan's threat model (the new host script and the workspace script are the planned surfaces).

## Cleanup performed

Removed all test containers, the test network and volumes, the locally built `coder-backup-tools:a1u-alpine3.25.1` image and the pulled `amazon/aws-cli:2.44.5` image (the script rebuilds/pulls them on first real use). No existing `coder-*-home` volume was touched (the script's name filter matched only the fake `a1a1a1a1-...` ids). The real `.env` was never read; the Coder stack was never touched. Harnesses (not committed) are in `/private/tmp/claude-501/s/005119098494/scratchpad/a1u/` (`backup-e2e.sh`, `wip-e2e.sh`, `wip-scenarios.sh`, `stamp.py`).

## Self-Check: PASSED

- scripts/backup-to-s3.sh, scripts/wip-autosave.sh, .env.example, README.md: present, committed.
- Commits 9e14309, bfbe83e, 682b8a9 (public) and 012dfb4 (private) exist in their repos.
