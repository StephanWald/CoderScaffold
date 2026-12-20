---
phase: quick-261220-dgr
plan: 01
type: execute
wave: 1
depends_on: []
files_modified:
  - compose.yaml
  - scripts/backup.sh
  - scripts/restore.sh
  - scripts/backup-to-s3.sh
  - scripts/push-templates.sh
  - .env.example
  - scripts/check-host.sh
  - scripts/update-coder.sh
  - README.md
autonomous: true
requirements:
  - QUICK-dgr

estimate:
  tokens: 110000
  raw_tokens: 110000
  tasks: 3
  confidence: low

must_haves:
  truths:
    - "With CODER_DATA_DIR unset, nothing changes on existing hosts: `docker compose --env-file /dev/null config` is byte-identical to the base commit f07ecf1, scripts/backup.sh still writes `<repo>/backups/coder-*.dump`, and the S3 staging dir and lock stay under `<repo>/backups`"
    - "With CODER_DATA_DIR=/srv/coder, the host folders move to the data volume: the compose bind source is /srv/coder/bbj-assets, backup.sh dumps to /srv/coder/backups, backup-to-s3.sh stages in /srv/coder/backups/s3-staging and locks in /srv/coder/backups, and push-templates.sh stages into /srv/coder/bbj-assets"
    - "Specific overrides still win over CODER_DATA_DIR: BBJ_ASSETS_PATH (compose and push-templates.sh), BACKUP_STAGING_DIR (backup-to-s3.sh) and CODER_PG_DATA_DIR (compose). CODER_DATA_DIR never moves Postgres off the coder_pgdata named volume, so existing data is never orphaned"
    - "scripts/check-host.sh is read-only, non-interactive and bash 3.2 compatible. It exits 0 (ok), 1 (warning) or 2 (error). It warns when CODER_DATA_DIR, Docker's data-root or, with the containerd image store, containerd's root is on the same filesystem as / or under /usr. It errors when CODER_DATA_DIR does not exist. Docker paths it cannot see from the host (Docker Desktop VM) are reported as INFO, not as a crash. scripts/update-coder.sh runs it and only prints a warning if it fails"
    - "README section 'Partitioning a new host' covers: what lives where; the /srv/coder layout; why not /usr; fstab by UUID without nofail; daemon.json data-root /srv/coder/docker; containerd root for the containerd image store (the default on fresh Docker Engine 29+ installs, which data-root does not move); the RequiresMountsFor=/srv/coder systemd drop-in; CODER_DATA_DIR and how overrides take precedence; migrating an existing host (stop, rsync -aHAX, switch, start, verify, then remove the old copy); and verification with check-host.sh"
    - "The Coder image reference is unchanged, templates/ is untouched, .env is never read or modified, and every touched script passes bash -n and shellcheck (koalaman/shellcheck:stable)"
  artifacts:
    - path: compose.yaml
      provides: "Nested-default bind source for BBj assets: BBJ_ASSETS_PATH, then CODER_DATA_DIR/bbj-assets, then ./bbj-assets"
      contains: "${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"
    - path: scripts/backup.sh
      provides: "Dump directory derived from CODER_DATA_DIR (default <repo>/backups)"
      contains: "CODER_DATA_DIR resolution"
    - path: scripts/backup-to-s3.sh
      provides: "Staging and lock dirs derived from CODER_DATA_DIR; BACKUP_STAGING_DIR still wins"
      contains: "CODER_DATA_DIR resolution"
    - path: scripts/push-templates.sh
      provides: "Asset folder derived exactly like compose.yaml; cp failure is warn-and-continue"
      contains: "${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"
    - path: scripts/check-host.sh
      provides: "Host partitioning check with exit codes 0/1/2 and a CHECK_HOST_STATUS= line"
      contains: "CHECK_HOST_STATUS="
    - path: README.md
      provides: "Partitioning a new host section + CODER_DATA_DIR references in the backup and BBj sections"
      contains: "## Partitioning a new host"
  key_links:
    - from: compose.yaml
      to: scripts/push-templates.sh
      via: "Both resolve the BBj asset folder with the same expression ${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}, relative to the repo root, so the folder the script stages into is the folder compose mounts at /mnt/bbj-assets"
    - from: scripts/backup-to-s3.sh
      to: scripts/backup.sh
      via: "backup-to-s3.sh runs backup.sh as a child, which inherits the exported CODER_DATA_DIR and reports the dump path in its BACKUP_FILE= line, so the encrypted DB dump and BACKUP_KEEP_LOCAL_DUMP follow CODER_DATA_DIR"
    - from: scripts/update-coder.sh
      to: scripts/check-host.sh
      via: "After the pre-flight checks, update-coder.sh runs \"${SCRIPT_DIR}/check-host.sh\"; a non-zero exit only prints a WARN and never aborts the upgrade"
---

<objective>
Make the Coder host data location configurable, so a new machine can keep all Coder data on a separate data volume (for example /srv/coder) while / holds only the OS. Existing hosts must behave exactly as they do today.

The work has two levers, and the README has to explain both:
1. Docker's own storage: data-root and, with the containerd image store, containerd's root. This is where every named volume lives (the coder_pgdata database, the `coder-<workspace-id>-home` workspace homes, the `coder-<owner-uuid>-claude` shared config volumes, coder_home), along with images and container layers. Pointing Docker's storage at /srv/coder moves all of it. No template change is needed.
2. A new CODER_DATA_DIR variable (default ".") for the host folders that this scaffold bind-mounts or writes: backups/, bbj-assets/ and the S3 staging dir.

Purpose: The user asked how to partition new machines so the core volume is not the data volume ("a volume that holds all the data related to the Coder environment, including the database, the workspaces, the homes"). They also floated /usr for this. The plan answers with /srv/coder and the README explains why /usr is the wrong place.

Output: the CODER_DATA_DIR wiring in compose.yaml and 4 scripts, an updated .env.example, the new scripts/check-host.sh, a warn-only call from update-coder.sh, and a README section "Partitioning a new host".

Planner note (research-derived correction to the request): Docker's docs (docs.docker.com/engine/daemon, fetched during planning) state that on fresh Docker Engine 29.0+ installs the containerd image store is the default. In that mode, image contents and container snapshots live in /var/lib/containerd, and `data-root` does NOT move them. Only volumes and configs stay under data-root. This Mac's Docker 29.7.2 shows `Driver=overlayfs` with `driver-type io.containerd.snapshotter.v1`. A daemon.json data-root change alone would therefore leave every workspace image on /. The plan covers containerd's root in the README and in check-host.sh so the stated goal ("images and container layers land on the data volume") actually holds.
</objective>

<execution_context>
@~/.claude/gsd-core/workflows/execute-plan.md
@~/.claude/gsd-core/templates/summary.md
</execution_context>

<context>
@.planning/STATE.md
@CLAUDE.md

Hard rules for the executor (from the request and the orchestrator):
- NEVER read, cat, grep, copy or modify `.env`. Scripts may keep sourcing it as they do today, but every runtime test below runs a COPY of the script inside a `mktemp -d` tree that has no `.env`.
- Do NOT run `docker compose up`/`pull`, `scripts/push-templates.sh`, or `scripts/update-coder.sh` (only `scripts/update-coder.sh --help`, which exits during argument parsing, is allowed). Do NOT run the real `scripts/backup.sh` or `scripts/backup-to-s3.sh` against the stack; use the fake-docker harnesses in the verify blocks. `docker compose ... config` is allowed: it only renders the file.
- Do NOT change the Coder image reference (compose.yaml line 5). Do NOT touch anything under `templates/`. Do NOT push.
- Base commit for "unchanged" comparisons: `f07ecf1acddaaa8ed31c7db0f67a10c52d61142e` (HEAD at planning time). Do not use `HEAD` for baselines, because HEAD moves with each task commit.
- Commits: one or more atomic commits per task. Stage explicit paths only (`git add <file>...`, never `-A`/`.`). Message prefix `feat(quick-261220-dgr):` for code and `docs(quick-261220-dgr):` for README-only commits. End every message with the trailer line `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. The orchestrator commits PLAN, SUMMARY and STATE, so do not commit `.planning/`.
- shellcheck command (the image is already pulled locally): `docker run --rm -v "$PWD":/mnt koalaman/shellcheck:stable <files>` (v0.11.0). At the base commit, `scripts/backup-to-s3.sh` already has 3 warnings (SC2319 line 136, SC2034 FINAL_STATUS line 170, SC2034 `base` line 357), so its baseline rc is 1. Task 2 fixes them because the script is touched and must end clean.
- macOS `/bin/bash` is 3.2.57. Runtime tests invoke `/bin/bash <script>` on purpose to prove bash 3.2 compatibility. The agent shell is zsh: keep the verify commands as written (no unquoted word-splitting tricks).

CODER_DATA_DIR resolution contract. Implement it identically in scripts/backup.sh, scripts/backup-to-s3.sh and scripts/check-host.sh, under one marker comment line containing the exact text `CODER_DATA_DIR resolution (keep identical in backup.sh, backup-to-s3.sh, check-host.sh)`:
- Input V = CODER_DATA_DIR after `.env` has been sourced (check-host.sh: its `--data-dir` argument wins over V).
- V unset, empty, `.` or `./` gives DATA_DIR = PROJECT_ROOT. Default paths therefore stay byte-identical to today's `${PROJECT_ROOT}/backups/...`.
- V starts with `/` gives DATA_DIR = V with one trailing `/` removed, except that V = `/` stays `/`.
- Any other V gives DATA_DIR = PROJECT_ROOT/V, with one leading `./` and one trailing `/` removed. This matches compose, which resolves relative bind sources against the compose.yaml directory (the repo root).
- Children are built as `"${DATA_DIR%/}/backups"` (so `/` gives `/backups`, never `//backups`). The script keeps BACKUP_DIR = that value.
- Bash 3.2 only: use `case` patterns and `${var%/}` / `${var#./}`. No `[[ -v ]]`, no `${var,,}`, no associative arrays, no `realpath` (macOS lacks it by default).

Precedence contract (document the same order in compose comments, .env.example and README):
- BBj assets: BBJ_ASSETS_PATH, then `${CODER_DATA_DIR}/bbj-assets`, then `./bbj-assets`.
- Backups (DB dumps, s3 lock): `${CODER_DATA_DIR}/backups`, defaulting to `./backups`. No new override variable.
- S3 staging: BACKUP_STAGING_DIR, then `${CODER_DATA_DIR}/backups/s3-staging`.
- Postgres: CODER_PG_DATA_DIR, then the `coder_pgdata` named volume. NOT derived from CODER_DATA_DIR, because that would silently switch an existing install from the named volume to an empty bind mount. On a partitioned host the named volume already sits on the data volume via Docker's data-root. `CODER_PG_DATA_DIR=/srv/coder/postgres` is documented only as an opt-in for fresh installs.

Facts verified during planning (no need to re-derive):
- Compose v5.3.1 here resolves the nested default `${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}` correctly. Unset or empty gives `<repo>/bbj-assets`, `CODER_DATA_DIR=/srv/coder` gives `/srv/coder/bbj-assets`, and BBJ_ASSETS_PATH set gives BBJ_ASSETS_PATH.
- `git show f07ecf1:compose.yaml` rendered with `-f <tmp> --project-directory .` is byte-identical to rendering the live compose.yaml at base, so the diff-based "unchanged" gate is sound.
- The fake-docker harnesses in Task 1 and Task 2 were run against the base-commit scripts. The default cases pass, and the CODER_DATA_DIR cases fail (count 0) before the change, so they are real change gates.
- scripts/push-templates.sh runs under `set -euo pipefail`. Its unguarded `cp ... "${ASSETS}/Dockerfile"` (around line 147) would ABORT the whole push if the asset dir is not writable. That path becomes reachable once the asset folder is derived instead of required (compose auto-creates a missing bind source as a root-owned dir).
- scripts/update-coder.sh prints its help with `sed -n '2,54p'` (line 76). Lines 2-54 are the header comment, which ends with the dashed line. Adding header lines means bumping that range.
- On this Mac, `docker info -f '{{.DockerRootDir}}'` gives `/var/lib/docker` (not visible on the host), `{{.Driver}}` gives `overlayfs`, `{{json .DriverStatus}}` gives `[["driver-type","io.containerd.snapshotter.v1"]]`, and `/etc/containerd/config.toml` is absent. `df -P /` mounts on `/`, while the repo and `mktemp -d` dirs mount on `/System/Volumes/Data` (a different filesystem).
- Workspace named volumes: `coder-<workspace-id>-home` (templates/docker/main.tf line 471) and `coder-<owner-uuid>-claude` (main.tf line 92 comment). Compose volumes: `coder_coder_pgdata`, `coder_coder_home`.
</context>

<tasks>

<task type="tracer">
  <name>Task 1 (tracer): CODER_DATA_DIR end to end — compose bind source + backup.sh dump directory</name>
  <files>compose.yaml, scripts/backup.sh</files>
  <read_first>compose.yaml (lines 1-10, 67-108), scripts/backup.sh (whole file, 151 lines)</read_first>
  <action>
Wire ONE path through both layers the change touches: the compose bind mount (container side) and a host script (backup.sh). This proves the nested compose default and the shared script resolution contract before Task 2 copies the same pattern into the other scripts.

compose.yaml:
- Line 76: change the bind source of the BBj asset mount to the nested default `${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}` and keep the `:/mnt/bbj-assets:ro` target and flags exactly. Rewrite the comment above it (lines 73-75) to keep the existing licence/build-context sentence and add the precedence: BBJ_ASSETS_PATH, then CODER_DATA_DIR/bbj-assets, then ./bbj-assets (see README "Partitioning a new host").
- Lines 93 and 107-108: keep the interpolation `${CODER_PG_DATA_DIR:-coder_pgdata}:/var/lib/postgresql/data` byte-identical. Only extend the trailing comments to say: CODER_DATA_DIR deliberately does not move Postgres (switching an existing install to a bind mount would orphan its data); on a partitioned host the named volume already lives on the data volume via Docker's data-root; `CODER_PG_DATA_DIR=/srv/coder/postgres` is the opt-in bind path for fresh Linux installs (chown 999:999).
- Line 5 (image) must not change. Add no other keys.

scripts/backup.sh:
- After the POSTGRES_* defaults block (around line 43), add the CODER_DATA_DIR resolution block exactly as the contract in <context> describes. Its first line is the marker comment, and it sets DATA_DIR and BACKUP_DIR.
- Replace the two hard-coded `${PROJECT_ROOT}/backups` uses (DUMP_FILE, line 49, and the `mkdir -p`, line 50) with BACKUP_DIR. Keep the timestamp format, `chmod 600`, the integrity checks, the `cd "${PROJECT_ROOT}"` (compose needs it) and the final `BACKUP_FILE=<path>` line unchanged. backup-to-s3.sh parses that line.
- Update the header: line 2 now says it writes to `${CODER_DATA_DIR:-.}/backups/`, and add one comment line noting that CODER_DATA_DIR (from .env or the environment; relative values resolve against the repo root) sets the dump directory.

Commit: `feat(quick-261220-dgr): CODER_DATA_DIR for the BBj asset mount and backup.sh (tracer)`.
  </action>
  <verify>
    <automated>bash -n scripts/backup.sh && docker run --rm -v "$PWD":/mnt koalaman/shellcheck:stable scripts/backup.sh && test "$(grep -c 'CODER_DATA_DIR resolution' scripts/backup.sh)" -ge 1 && test "$(grep -cF 'image: ${CODER_REPO:-ghcr.io/coder/coder}:${CODER_VERSION:-v2.39.7}' compose.yaml)" -eq 1 && test "$(grep -cF '${CODER_PG_DATA_DIR:-coder_pgdata}:/var/lib/postgresql/data' compose.yaml)" -eq 1 && T=$(mktemp -d) && git show f07ecf1acddaaa8ed31c7db0f67a10c52d61142e:compose.yaml > "$T/base.yaml" && env -u CODER_DATA_DIR -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR docker compose --env-file /dev/null -f "$T/base.yaml" --project-directory . config > "$T/base.out" && env -u CODER_DATA_DIR -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR docker compose --env-file /dev/null config > "$T/new.out" && diff "$T/base.out" "$T/new.out" && env -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR CODER_DATA_DIR=/srv/coder docker compose --env-file /dev/null config > "$T/srv.out" && grep -q 'source: /srv/coder/bbj-assets' "$T/srv.out" && grep -q 'source: coder_pgdata' "$T/srv.out" && env -u CODER_PG_DATA_DIR CODER_DATA_DIR=/srv/coder BBJ_ASSETS_PATH=/opt/bbj docker compose --env-file /dev/null config | grep -q 'source: /opt/bbj' && mkdir -p "$T/bin" "$T/repo/scripts" && printf '#!/bin/sh\ncase "$*" in *pg_dump*) printf PGDMP;; esac\nexit 0\n' > "$T/bin/docker" && chmod +x "$T/bin/docker" && cp scripts/backup.sh "$T/repo/scripts/" && env -u CODER_DATA_DIR PATH="$T/bin:$PATH" /bin/bash "$T/repo/scripts/backup.sh" 2>/dev/null | grep -q "^BACKUP_FILE=$T/repo/backups/coder-" && env PATH="$T/bin:$PATH" CODER_DATA_DIR="$T/data" /bin/bash "$T/repo/scripts/backup.sh" 2>/dev/null | grep -q "^BACKUP_FILE=$T/data/backups/coder-" && env PATH="$T/bin:$PATH" CODER_DATA_DIR=rel /bin/bash "$T/repo/scripts/backup.sh" 2>/dev/null | grep -q "^BACKUP_FILE=$T/repo/rel/backups/coder-" && env PATH="$T/bin:$PATH" CODER_DATA_DIR=. /bin/bash "$T/repo/scripts/backup.sh" 2>/dev/null | grep -q "^BACKUP_FILE=$T/repo/backups/coder-" && echo TRACER-PASS; rm -rf "$T"</automated>
  </verify>
  <done>
- Gate baselines: `grep -c 'CODER_DATA_DIR resolution' scripts/backup.sh` [HEAD=0 EXPECT>=1]. The `image:` line count [HEAD=1 EXPECT==1]. The pgdata interpolation count [HEAD=1 EXPECT==1]. The rendered config with all three vars unset diffs empty against f07ecf1 [HEAD=empty EXPECT=empty]. `CODER_DATA_DIR=/srv/coder` renders `source: /srv/coder/bbj-assets` [HEAD=absent EXPECT=present] while Postgres stays `source: coder_pgdata`. BBJ_ASSETS_PATH still wins.
- The fake-docker harness (bash 3.2) shows backup.sh writing `<repo>/backups` when CODER_DATA_DIR is unset or `.`, `$T/data/backups` when it is absolute, and `<repo>/rel/backups` when it is relative. The command prints TRACER-PASS.
- shellcheck rc 0 on backup.sh. One commit with the stated message and trailer.
  </done>
</task>

<task type="auto">
  <name>Task 2: Extend CODER_DATA_DIR to restore.sh, backup-to-s3.sh, push-templates.sh and .env.example</name>
  <files>scripts/restore.sh, scripts/backup-to-s3.sh, scripts/push-templates.sh, .env.example</files>
  <read_first>scripts/backup.sh (the resolution block written in Task 1: copy it verbatim), scripts/restore.sh (lines 1-50), scripts/backup-to-s3.sh (lines 1-60, 80-175, 205-270, 325-360), scripts/push-templates.sh (lines 1-30, 115-250), .env.example (whole file, 131 lines)</read_first>
  <action>
scripts/backup-to-s3.sh:
- In the configuration section (after `.env` is sourced, before STAGING_BASE at line 109), paste the CODER_DATA_DIR resolution block from backup.sh verbatim (same marker comment, same DATA_DIR/BACKUP_DIR semantics).
- STAGING_BASE default becomes `${BACKUP_DIR}/s3-staging`. BACKUP_STAGING_DIR still wins, and the existing relative-to-PROJECT_ROOT handling for a relative BACKUP_STAGING_DIR stays as is.
- LOCK_DIR (line 165) becomes `${BACKUP_DIR}/.backup-to-s3.lock`, and the `mkdir -p "${PROJECT_ROOT}/backups"` at line 238 becomes `mkdir -p "${BACKUP_DIR}"` (still `|| exit 3`).
- Extend the docker `-v` safety guard (lines 142-144, exit 2 via die_cfg) so it also covers BACKUP_DIR: no `:` and no newline in the staging base, BACKUP_DIR or project path.
- Header (lines 22-36): add CODER_DATA_DIR to the Optional list (sets the backups dir, the staging default and the lock location, and is inherited by backup.sh, so the DB dump and BACKUP_KEEP_LOCAL_DUMP follow it). Change the BACKUP_STAGING_DIR default text to `${CODER_DATA_DIR}/backups/s3-staging` (CODER_DATA_DIR defaults to the repo root).
- Fix the 3 pre-existing shellcheck warnings so the touched script ends clean, without changing behaviour. SC2319 at line 136: add a targeted `# shellcheck disable=SC2319` directive with a one-line reason (the status of the `[[ =~ ]]` test is intended, because 2 means the regex failed to compile). SC2034 FINAL_STATUS at line 170: it is assigned once and never read, so delete the assignment. SC2034 `base` at line 357: it is only declared in the `local` list, so remove it from that list.
- Keep set -uo pipefail, the exit-code contract (0/1/2/3), bash 3.2 compatibility and every other line as they are.

scripts/push-templates.sh (confirmed: it reads the asset folder for Dockerfile staging and jars.json generation, so CODER_DATA_DIR must apply here too):
- Line 139: derive the asset folder with exactly the compose expression `ASSETS="${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"`. Add a comment saying it mirrors compose.yaml's bind source and that relative values resolve against the repo root because the script has already cd'ed to PROJECT_ROOT (line 70), just as compose resolves them against the compose.yaml directory.
- Line 178 inside `_generate_jars_json`: same expression for the `local assets=` value.
- The path can no longer be empty, so remove the two now-unreachable empty-path WARN branches (the staging `-z` branch at lines 140-141 and the jars.json `-z` branch at lines 235-236). Reword the remaining "does not exist" / "no *.jar files" WARNs to print the resolved path and to name both variables (BBJ_ASSETS_PATH or CODER_DATA_DIR) as the way to point it elsewhere. Update the comments at lines 134-137 and 173 to match.
- Make the Dockerfile staging warn-and-continue under set -e. Add a not-writable check (`-w`) as its own WARN branch before the copy, and wrap the `cp` so a failure prints a WARN instead of aborting. This honours the file's documented "never block pushes of the non-BBj templates" rule now that compose may auto-create the folder root-owned.
- Header line 6 area: add one line saying the BBj asset folder is BBJ_ASSETS_PATH, or else CODER_DATA_DIR/bbj-assets, or else ./bbj-assets.
- Behaviour note for the SUMMARY: a host that sets neither variable now stages into ./bbj-assets (which is what compose mounts) instead of skipping with a warning. Hosts that set BBJ_ASSETS_PATH (every .env copied from the old example) are unchanged.

scripts/restore.sh:
- Header (lines 4-5) and the usage example (line 36): show the dump path as `./backups/coder-...dump` (default) and mention `$CODER_DATA_DIR/backups/` when CODER_DATA_DIR is set. Argument validation still runs before `.env` is sourced, so print the hint statically and do not resolve anything there. No logic change.

.env.example:
- Add a new section `# ── Host data location (optional) ──` directly after the Coder Server block (before the Google login block). It explains that CODER_DATA_DIR (default `.`, the repo checkout) is where the host folders go: `backups/` (DB dumps, S3 staging and lock) and `bbj-assets/`. It also says that Docker named volumes (the database, workspace homes, per-owner Claude volumes, coder_home), images and container layers do NOT follow this variable but follow Docker's data-root / containerd root (see README "Partitioning a new host"), that specific overrides (BBJ_ASSETS_PATH, BACKUP_STAGING_DIR, CODER_PG_DATA_DIR) win, and that relative values resolve against the repo root. End it with the commented example line `# CODER_DATA_DIR=/srv/coder`.
- Postgres storage block (lines 69-80): add that on a partitioned host the named volume already lives on the data volume via Docker's data-root, and that the bind-mount opt-in on a data volume would be `/srv/coder/postgres` for fresh installs only (an existing database needs backup + restore, not a variable flip).
- S3 block: change the BACKUP_KEEP_LOCAL_DUMP comment "in ./backups" to "in $CODER_DATA_DIR/backups", and show the BACKUP_STAGING_DIR default as `$CODER_DATA_DIR/backups/s3-staging`.
- BBjServices block (lines 113-125): comment out the uncommented BBJ_ASSETS_PATH assignment (prefix it with `# `). Above it, say the default is `$CODER_DATA_DIR/bbj-assets` (./bbj-assets when CODER_DATA_DIR is unset), to set it only for a folder outside CODER_DATA_DIR, and that when set it wins over CODER_DATA_DIR. Note that older .env copies still contain it uncommented and it then wins (see README). While rewriting this comment, drop the stale combinations.json sentences: that manifest was deleted in quick 260902-8mp and the jars are discovered from the folder, as STATE.md flagged.
- Do not touch any other variable. Never open the real `.env`.

Commit: `feat(quick-261220-dgr): CODER_DATA_DIR in restore, backup-to-s3, push-templates and .env.example`.
  </action>
  <verify>
    <automated>bash -n scripts/restore.sh && bash -n scripts/backup-to-s3.sh && bash -n scripts/push-templates.sh && docker run --rm -v "$PWD":/mnt koalaman/shellcheck:stable scripts/backup.sh scripts/restore.sh scripts/backup-to-s3.sh scripts/push-templates.sh && test "$(grep -c 'CODER_DATA_DIR resolution' scripts/backup-to-s3.sh)" -ge 1 && test "$(grep -cF 'BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets' scripts/push-templates.sh)" -ge 2 && test "$(grep -c 'BBJ_ASSETS_PATH is not set' scripts/push-templates.sh)" -eq 0 && test "$(grep -c '^BBJ_ASSETS_PATH=' .env.example)" -eq 0 && test "$(grep -c '^# CODER_DATA_DIR=' .env.example)" -ge 1 && test "$(grep -c 'CODER_DATA_DIR' scripts/restore.sh)" -ge 1 && env -u CODER_DATA_DIR -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR docker compose --env-file .env.example config | grep -q "source: $PWD/bbj-assets" && git diff --quiet f07ecf1acddaaa8ed31c7db0f67a10c52d61142e -- templates && T=$(mktemp -d) && mkdir -p "$T/bin" "$T/repo/scripts" && printf '#!/bin/sh\nexit 0\n' > "$T/bin/docker" && chmod +x "$T/bin/docker" && cp scripts/backup-to-s3.sh scripts/backup.sh "$T/repo/scripts/" && env -u BACKUP_STAGING_DIR PATH="$T/bin:$PATH" CODER_DATA_DIR="$T/data" BACKUP_S3_BUCKET=dgr-test-bucket BACKUP_S3_REGION=eu-central-1 BACKUP_HOST_ID=dgr-test BACKUP_AGE_RECIPIENT=age1qqqqqqqq BACKUP_AWS_USE_INSTANCE_ROLE=true BACKUP_INCLUDE_DB=false /bin/bash "$T/repo/scripts/backup-to-s3.sh" --dry-run 2>/dev/null | grep -q '^BACKUP_S3_STATUS=dry-run' && ls "$T"/data/backups/s3-staging/*/manifest.json && test ! -e "$T/data/backups/.backup-to-s3.lock" && env PATH="$T/bin:$PATH" CODER_DATA_DIR="$T/data" BACKUP_STAGING_DIR="$T/stage" BACKUP_S3_BUCKET=dgr-test-bucket BACKUP_S3_REGION=eu-central-1 BACKUP_HOST_ID=dgr-test BACKUP_AGE_RECIPIENT=age1qqqqqqqq BACKUP_AWS_USE_INSTANCE_ROLE=true BACKUP_INCLUDE_DB=false /bin/bash "$T/repo/scripts/backup-to-s3.sh" --dry-run 2>/dev/null | grep -q '^BACKUP_S3_STATUS=dry-run' && ls "$T"/stage/*/manifest.json && env -u CODER_DATA_DIR -u BACKUP_STAGING_DIR PATH="$T/bin:$PATH" BACKUP_S3_BUCKET=dgr-test-bucket BACKUP_S3_REGION=eu-central-1 BACKUP_HOST_ID=dgr-test BACKUP_AGE_RECIPIENT=age1qqqqqqqq BACKUP_AWS_USE_INSTANCE_ROLE=true BACKUP_INCLUDE_DB=false /bin/bash "$T/repo/scripts/backup-to-s3.sh" --dry-run 2>/dev/null | grep -q '^BACKUP_S3_STATUS=dry-run' && ls "$T"/repo/backups/s3-staging/*/manifest.json && { env PATH="$T/bin:$PATH" CODER_DATA_DIR="$T/da:ta" BACKUP_STAGING_DIR="$T/stage" BACKUP_S3_BUCKET=dgr-test-bucket BACKUP_S3_REGION=eu-central-1 BACKUP_HOST_ID=dgr-test BACKUP_AGE_RECIPIENT=age1qqqqqqqq BACKUP_AWS_USE_INSTANCE_ROLE=true BACKUP_INCLUDE_DB=false /bin/bash "$T/repo/scripts/backup-to-s3.sh" --dry-run >/dev/null 2>&1; test $? -eq 2; } && test ! -e "$T/da:ta" && echo EXPAND-PASS; rm -rf "$T"</automated>
  </verify>
  <done>
- Gate baselines: shellcheck over the 4 scripts [HEAD rc=1 (backup-to-s3.sh: 3 warnings) EXPECT rc=0]. `grep -cF 'BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets' scripts/push-templates.sh` [HEAD=0 EXPECT>=2]. `grep -c 'BBJ_ASSETS_PATH is not set' scripts/push-templates.sh` [HEAD=2 EXPECT==0]. `grep -c '^BBJ_ASSETS_PATH=' .env.example` [HEAD=1 EXPECT==0]. `grep -c '^# CODER_DATA_DIR=' .env.example` [HEAD=0 EXPECT>=1]. `grep -c CODER_DATA_DIR scripts/restore.sh` [HEAD=0 EXPECT>=1]. .env.example still renders `source: <repo>/bbj-assets` [HEAD=present EXPECT=present]. No diff under templates/ [EXPECT 0 files].
- The fake-docker dry-run harness (bash 3.2) checks four cases. CODER_DATA_DIR=$T/data stages in `$T/data/backups/s3-staging/<RUN_ID>/manifest.json` and the lock is released. BACKUP_STAGING_DIR still wins (`$T/stage`). Unset still stages in `<repo>/backups/s3-staging`. A data dir containing `:` exits 2 (config error) before any docker call. The command prints EXPAND-PASS.
- One commit with the stated message and trailer.
  </done>
</task>

<task type="auto">
  <name>Task 3: scripts/check-host.sh + warn-only call from update-coder.sh + README "Partitioning a new host"</name>
  <files>scripts/check-host.sh, scripts/update-coder.sh, README.md</files>
  <read_first>scripts/backup.sh (resolution block + .env sourcing pattern: copy both), scripts/update-coder.sh (lines 1-80 header + usage, 136-166 pre-flight), README.md (lines 13-60 Prerequisites/Quick start/Postgres intro, 344-397 Backup & restore, 677-712 S3 configure-and-run, 833-846 Rollback, 970-1020 BBj assets), templates/docker/main.tf lines 85-95 (volume naming only; do not edit)</read_first>
  <action>
scripts/check-host.sh (new file, mode 755: run `chmod +x` and make sure git records 100755):
- `#!/usr/bin/env bash` and `set -uo pipefail` (no `-e`: every check must run). Bash 3.2 compatible: no associative arrays, no mapfile, no `${x,,}`, no `[[ -v ]]`.
- Header comment in the style of backup.sh: purpose (read-only check that the Coder data lives on a different filesystem than `/`, see README "Partitioning a new host"), usage `scripts/check-host.sh [--data-dir PATH] [-h|--help]`, the checks below, the exit codes (0 = all OK/INFO, 1 = at least one WARN, 2 = ERROR: usage error or CODER_DATA_DIR missing), and that it never changes anything and is safe for cron/update hooks.
- Path setup + `.env` sourcing: copy the SCRIPT_DIR/PROJECT_ROOT lines and the canonical `set -a` sourcing block from backup.sh. When `.env` is missing, print an INFO line instead of a WARN.
- Arguments: `--data-dir PATH` and `--data-dir=PATH` (these override CODER_DATA_DIR), `-h|--help` (print the header to stdout, exit 0), anything else (print usage to stderr, exit 2).
- CODER_DATA_DIR: paste the resolution block from backup.sh verbatim (same marker comment). The `--data-dir` value replaces V before resolution.
- Report format, all on stdout, one finding per line, each line starting with exactly one of `OK: `, `INFO: `, `WARN: `, `ERROR: `. Findings about the data dir start `<LEVEL>: CODER_DATA_DIR`, findings about Docker's data-root start `<LEVEL>: Docker data-root`, and findings about containerd start `<LEVEL>: containerd root`. The last line is `CHECK_HOST_STATUS=ok|warn|error`. The exit code is the highest severity seen (OK/INFO 0, WARN 1, ERROR 2).
- Filesystem helper: the mount point of a path is everything from field 6 onward of line 2 of `df -P <path>`, joined with single spaces (mount points can contain spaces). This works the same on macOS and Linux. Two paths are on the same filesystem when their mount points are equal. If df fails for `/`, report ERROR.
- Check A, CODER_DATA_DIR. If the directory does not exist: ERROR, with a message that the data volume may not be mounted. If it is on the same mount point as `/`: WARN, naming the mount point and pointing to README "Partitioning a new host". Otherwise: OK, naming the path and its mount point. Additionally, if the path is `/usr` or below it: a separate WARN whose text contains `under /usr` and recommends /srv/coder.
- Check B, Docker data-root. If `docker` is not on PATH, or `docker info -f '{{.DockerRootDir}}'` fails or prints nothing: WARN (cannot check). If the printed path is not a directory on this host: INFO "not visible on this host (Docker Desktop VM or remote daemon); skipped". This is not a failure. Otherwise compare with `/` exactly as in Check A (WARN when the same, OK when different), plus the same `under /usr` WARN.
- Check C, containerd image store. Only when `docker info -f '{{json .DriverStatus}}'` contains `io.containerd.snapshotter`: the containerd root is the first top-level `root = "..."` assignment in /etc/containerd/config.toml (top-level means before the first `[section]` header; strip the quotes and whitespace; ignore commented lines), defaulting to /var/lib/containerd when the file or the key is absent or unreadable. Then use the same visible / same-filesystem / under-/usr logic as Check B, with lines starting `<LEVEL>: containerd root`. The WARN explains that images and container layers live there and that `data-root` does not move them. Otherwise print one INFO line saying the classic storage driver keeps images under data-root.
- On macOS (`uname -s` is Darwin), print one extra INFO line that Docker Desktop keeps its data inside its VM. Do NOT skip or change any check on Darwin: path visibility alone decides (the tests depend on this).
- The script must not create, modify or delete anything, and must not prompt.

scripts/update-coder.sh:
- Directly after the pre-flight block that checks compose.yaml (around line 150) and before "Resolve target version", add a block that prints a short heading, runs `"${SCRIPT_DIR}/check-host.sh"`, and on a non-zero exit prints a WARN to stderr with the exit code and the README section name, then continues. It must never abort, not even on exit 2, and it also runs in `--dry-run` (it is read-only). Guard it with `-x` so a missing script does not stop the upgrade either.
- Header: add 2-3 comment lines after the "Only the Coder control plane restarts" paragraph saying the script first runs scripts/check-host.sh as a warn-only host-layout check. Then bump the help range in `usage()` (line 76, currently `'2,54p'`) by exactly the number of lines added, so `--help` still ends at the header's dashed line and prints no line of code.

README.md:
- Add a top-level section `## Partitioning a new host (separate data volume)` between the Quick start section and `## Postgres storage: named volume vs host bind mount`. Put a horizontal rule before it, as the file does between sections. Subsections, in order:
  1. Intro (2-3 sentences): OS on `/`, all Coder data on one dedicated filesystem mounted at /srv/coder, so the OS can be reinstalled or resized and the data snapshotted or grown independently, and a full data disk cannot fill `/`.
  2. `### What lives where`: a table with columns Data / Stored in / Lands on the data volume via. Rows: Postgres database (named volume `coder_coder_pgdata`, via Docker data-root, or CODER_PG_DATA_DIR); workspace homes (`coder-<workspace-id>-home`, data-root); per-owner shared Claude/Codex config (`coder-<owner-uuid>-claude`, data-root); `coder_coder_home` (data-root); images, build cache and container layers (data-root with the classic overlay2 driver, containerd root with the containerd image store); database dumps (`$CODER_DATA_DIR/backups/`); S3 staging (`$CODER_DATA_DIR/backups/s3-staging/`, BACKUP_STAGING_DIR wins); BBj assets (`$CODER_DATA_DIR/bbj-assets/`, BBJ_ASSETS_PATH wins); this repo + `.env` (wherever you cloned it; small, may stay on `/`). One sentence: templates need no change, because every workspace volume is a Docker named volume.
  3. `### Recommended layout`: an indented directory tree for /srv/coder with docker/, containerd/, backups/, bbj-assets/ and an optional postgres/; sizing hints (`/` 30-50 GB; data volume sized for workspace images + homes); LVM recommended so it can grow later (`lvextend -r`).
  4. `### Why not \`/usr\``: /usr is FHS read-only, distro-managed, shareable program data. Package managers and OS upgrades own it, image-based and immutable distros mount or replace it read-only, and backup and reinstall tooling treats it as replaceable. Mutable service data belongs in /srv (FHS: data served by this system) or /var/lib. check-host.sh warns when Coder data is under /usr. The heading text must contain `Why not` followed by `/usr` in backticks.
  5. `### 1. Mount the data volume`: a bash block with an optional LVM sketch (pvcreate/vgcreate/lvcreate), mkfs (ext4, with xfs as an alternative), `mkdir -p /srv/coder`, `blkid` for the UUID, an fstab line by UUID (`UUID=<uuid> /srv/coder ext4 defaults 0 2`, noting pass 0 for xfs), `mount -a`, `findmnt /srv/coder`. Explain why UUID (device names such as /dev/sdb or nvme1n1 can change between boots) and in bold why NOT `nofail`: if the disk fails to mount, boot continues and Docker writes into the empty /srv/coder directory on `/`, silently filling `/` and hiding the real data once the disk returns.
  6. `### 2. Put Docker's storage on the data volume`: `/etc/docker/daemon.json` containing `{"data-root": "/srv/coder/docker"}` (merge with existing keys). A containerd image store paragraph: the default on fresh Docker Engine 29+ installs, detected by `docker info -f '{{.Driver}}'` printing `overlayfs` or `docker info -f '{{json .DriverStatus}}'` showing `io.containerd.snapshotter.v1`; in that mode images and container snapshots live in containerd's root (/var/lib/containerd) and `data-root` does not move them, so set the top-level `root = "/srv/coder/containerd"` in `/etc/containerd/config.toml`, keeping its existing `version` line (cite docs.docker.com/engine/daemon). Restart with `sudo systemctl restart containerd docker`, then verify with `docker info -f '{{.DockerRootDir}}'`. Best done before the first `docker compose up`.
  7. `### 3. Make Docker wait for the mount`: a drop-in `/etc/systemd/system/docker.service.d/10-coder-data.conf` with `[Unit]` and `RequiresMountsFor=/srv/coder`, the same for containerd.service when its root moved, then `sudo systemctl daemon-reload`. Effect: without the mount Docker does not start (a visible outage) instead of writing to `/`.
  8. `### 4. Point the scaffold at it`: `CODER_DATA_DIR=/srv/coder` in `.env`; create backups/ and bbj-assets/ owned by the operator user who runs the scripts/cron, with backups/ at mode 700 (dumps hold every secret; they are already 600) and bbj-assets/ readable by the coder container. Give the precedence list from <context>. Warn in bold that `.env` files copied from the old example contain an active BBJ_ASSETS_PATH=./bbj-assets line that wins over CODER_DATA_DIR, so delete or comment it out. Postgres: leave it on the named volume (already on the data volume via data-root); `CODER_PG_DATA_DIR=/srv/coder/postgres` (chown 999:999) is for fresh installs only, and an existing database moves only by backup and restore (link the Postgres storage section), never by flipping the variable.
  9. `### 5. Verify`: `./scripts/check-host.sh`, a sample of its OK/WARN lines, a table of exit codes 0/1/2, the note that `scripts/update-coder.sh` runs it warn-only, and that on macOS / Docker Desktop the Docker paths are INFO.
  10. `### Migrating an existing host`: numbered steps. (1) `./scripts/backup.sh` and copy the dump off-host. (2) Stop workspaces, then `docker compose down`. (3) `sudo systemctl stop docker.socket docker.service containerd.service` (docker.socket too, or any docker CLI call restarts the daemon mid-copy). (4) Mount the volume (step 1). (5) `sudo rsync -aHAX --numeric-ids /var/lib/docker/ /srv/coder/docker/`, plus the same for /var/lib/containerd/ to /srv/coder/containerd/ with the containerd image store (trailing slashes matter). (6) `rsync -a ./backups/ /srv/coder/backups/` and the same for bbj-assets, set CODER_DATA_DIR, and drop the old BBJ_ASSETS_PATH line. (7) Write daemon.json, the containerd root and the drop-ins (steps 2-3), then `sudo systemctl daemon-reload && sudo systemctl start containerd docker`. (8) Verify: DockerRootDir, `docker volume ls` lists coder_coder_pgdata and the `coder-…-home` volumes, `docker image ls` lists the workspace images, `docker compose up -d` gets both services healthy, sign in, start a workspace and check its files, and `./scripts/check-host.sh` exits 0. (9) Only then rename the old directories (`/var/lib/docker.pre-migration`, likewise containerd), keep them for a few days, then delete them. Add a short rollback paragraph: stop docker, remove data-root/root, move the old directory back, start.
- Elsewhere in README.md, replace hard-coded `./backups` statements with "`./backups/` (or `$CODER_DATA_DIR/backups/` when set)" wording: the backup.sh bullet (around line 357), the restore example (line 372), the retention paragraph (line 393), the S3 dry-run comment (line 691) and the rollback restore line (line 840). In the BBj "Where the files go" paragraph (lines 976-981), describe the default as `$CODER_DATA_DIR/bbj-assets` (`./bbj-assets` when unset) with BBJ_ASSETS_PATH as the override. Update the "If BBJ_ASSETS_PATH is unset" sentence (line 1016) to match the new derived default and the not-writable warning. In the Postgres storage section, add one sentence linking to the new section for data-volume hosts.
- Use prose and bash code blocks as the README already does. Do not touch templates/*/README.md.

Commits: `feat(quick-261220-dgr): check-host.sh partition check + warn-only call from update-coder.sh` (check-host.sh + update-coder.sh), then `docs(quick-261220-dgr): Partitioning a new host + CODER_DATA_DIR in README` (README.md).
  </action>
  <verify>
    <automated>bash -n scripts/check-host.sh && bash -n scripts/update-coder.sh && test -x scripts/check-host.sh && docker run --rm -v "$PWD":/mnt koalaman/shellcheck:stable scripts/check-host.sh scripts/update-coder.sh && test "$(grep -c 'CODER_DATA_DIR resolution' scripts/check-host.sh)" -ge 1 && test "$(grep -c 'check-host.sh' scripts/update-coder.sh)" -ge 2 && T=$(mktemp -d) && scripts/update-coder.sh --help > "$T/help" && grep -q 'check-host' "$T/help" && grep -q 'live deploy gate' "$T/help" && test "$(grep -c 'set -euo' "$T/help")" -eq 0 && tail -1 "$T/help" | grep -q -- '-----' && mkdir -p "$T/repo/scripts" "$T/bin" && cp scripts/check-host.sh "$T/repo/scripts/" && H="$T/repo/scripts/check-host.sh" && { /bin/bash "$H" --help >/dev/null; test $? -eq 0; } && { /bin/bash "$H" --bogus >/dev/null 2>&1; test $? -eq 2; } && { /bin/bash "$H" --data-dir /nonexistent-dgr-xyz > "$T/o1" 2>&1; test $? -eq 2; } && grep -q '^ERROR: CODER_DATA_DIR' "$T/o1" && grep -q '^CHECK_HOST_STATUS=error' "$T/o1" && { /bin/bash "$H" --data-dir / > "$T/o2" 2>&1; test $? -ge 1; } && grep -q '^WARN: CODER_DATA_DIR' "$T/o2" && { /bin/bash "$H" --data-dir /usr > "$T/o3" 2>&1; test $? -ge 1; } && grep -q '^WARN: .*under /usr' "$T/o3" && printf '#!/bin/sh\ncase "$*" in *DockerRootDir*) echo "$FAKE_ROOT";; esac\nexit 0\n' > "$T/bin/docker" && chmod +x "$T/bin/docker" && { env PATH="$T/bin:$PATH" FAKE_ROOT=/ /bin/bash "$H" --data-dir "$T" > "$T/o4" 2>&1; test $? -eq 1; } && grep -q '^OK: CODER_DATA_DIR' "$T/o4" && grep -q '^WARN: Docker data-root' "$T/o4" && { env PATH="$T/bin:$PATH" FAKE_ROOT="$T" /bin/bash "$H" --data-dir "$T" > "$T/o5" 2>&1; test $? -eq 0; } && grep -q '^OK: Docker data-root' "$T/o5" && grep -q '^CHECK_HOST_STATUS=ok' "$T/o5" && { /bin/bash "$H" --data-dir "$T" > "$T/o6" 2>&1; test $? -le 1; } && grep -q '^CHECK_HOST_STATUS=' "$T/o6" && test "$(grep -c '^## Partitioning a new host' README.md)" -eq 1 && test "$(grep -cF '"data-root": "/srv/coder/docker"' README.md)" -ge 1 && test "$(grep -c 'RequiresMountsFor=/srv/coder' README.md)" -ge 1 && test "$(grep -c 'rsync -aHAX' README.md)" -ge 1 && test "$(grep -c '/etc/containerd/config.toml' README.md)" -ge 1 && test "$(grep -c 'check-host.sh' README.md)" -ge 2 && test "$(grep -c 'CODER_DATA_DIR' README.md)" -ge 5 && test "$(grep -c 'nofail' README.md)" -ge 1 && test "$(grep -c 'Why not `/usr`' README.md)" -ge 1 && git diff --quiet f07ecf1acddaaa8ed31c7db0f67a10c52d61142e -- templates && echo CHECKHOST-PASS; rm -rf "$T"</automated>
    <human-check>Live gate on a real Linux host (operator, end of phase): run `./scripts/check-host.sh` before and after setting up /srv/coder. Before, expect WARN lines for data-root / containerd root on `/`; after, expect OK. Once that holds, follow the README migration steps on a non-critical host first.</human-check>
  </verify>
  <done>
- Gate baselines: `grep -c 'check-host.sh' scripts/update-coder.sh` [HEAD=0 EXPECT>=2]. `update-coder.sh --help` mentions check-host [HEAD=absent EXPECT=present] and still ends at the dashed line, still includes the header's last content line ("live deploy gate") and prints no code lines (`set -euo` count [HEAD=0 EXPECT==0]). README counts: `^## Partitioning a new host` [HEAD=0 EXPECT==1], `"data-root": "/srv/coder/docker"` [HEAD=0 EXPECT>=1], `RequiresMountsFor=/srv/coder` [HEAD=0 EXPECT>=1], `rsync -aHAX` [HEAD=0 EXPECT>=1], `/etc/containerd/config.toml` [HEAD=0 EXPECT>=1], `check-host.sh` [HEAD=0 EXPECT>=2], `CODER_DATA_DIR` [HEAD=0 EXPECT>=5], `nofail` [HEAD=0 EXPECT>=1], ``Why not `/usr` `` [HEAD=0 EXPECT>=1]. templates/ unchanged.
- check-host.sh under bash 3.2 gives: `--help` 0; an unknown flag 2; a missing data dir ERROR and 2; `--data-dir /` WARN and at least 1; `/usr` WARN containing "under /usr". With the fake docker it reports a data-root of `/` as WARN (exit 1) and a data-root on another filesystem as OK (exit 0, `CHECK_HOST_STATUS=ok`). With real Docker Desktop it exits 0 or 1 without crashing. The command prints CHECKHOST-PASS.
- Two commits (feat + docs) with the trailer. Nothing pushed.
  </done>
</task>

</tasks>

<threat_model>
## Trust Boundaries

| Boundary | Description |
|----------|-------------|
| operator `.env` / environment → scripts | CODER_DATA_DIR, BBJ_ASSETS_PATH and BACKUP_STAGING_DIR are operator-controlled paths that end up in `mkdir`, `cp` and `docker run -v` arguments |
| host filesystem layout → Docker daemon | Whether /srv/coder is really mounted decides where the daemon writes every named volume and image |
| executor sandbox → operator's live stack | Tests must not touch the real `.env`, the running stack or its volumes |

## STRIDE Threat Register

| Threat ID | Category | Component | Severity | Disposition | Mitigation Plan |
|-----------|----------|-----------|----------|-------------|-----------------|
| T-dgr-01 | Denial of service / Tampering | Data volume not mounted at boot | high | mitigate | README: fstab by UUID and explicitly without `nofail`; the `RequiresMountsFor=/srv/coder` drop-in for docker.service (and containerd.service), so Docker refuses to start rather than writing to `/`; check-host.sh errors (exit 2) when CODER_DATA_DIR is missing and warns when data-root / containerd root / CODER_DATA_DIR share `/` (Task 3) |
| T-dgr-02 | Denial of service / Repudiation | Silent orphaning of the Postgres database | high | mitigate | CODER_DATA_DIR never feeds the Postgres volume: the `${CODER_PG_DATA_DIR:-coder_pgdata}` interpolation stays byte-identical, and the Task 1 gate asserts that `CODER_DATA_DIR=/srv/coder` still renders `source: coder_pgdata`; README says an existing DB moves only by backup/restore |
| T-dgr-03 | Denial of service | Migration of /var/lib/docker (partial copy, daemon restarted mid-copy, old data deleted too early) | high | mitigate | README migration order: fresh `backup.sh` dump off-host first; stop docker.socket + docker + containerd; `rsync -aHAX --numeric-ids` with trailing slashes; verify DockerRootDir, volumes, images, health, a workspace's files and check-host exit 0 before renaming the old dir; delete only after a soak period; rollback paragraph |
| T-dgr-04 | Information disclosure | DB dumps moved to /srv/coder/backups | medium | mitigate | backup.sh keeps `chmod 600` on every dump (unchanged); README instructs backups/ to be operator-owned with mode 700; S3 staging keeps its existing 700/umask 077 handling |
| T-dgr-05 | Tampering | Path values injected into `docker run -v` (`:` or newline) in backup-to-s3.sh | medium | mitigate | The existing die_cfg guard is extended to BACKUP_DIR (derived from CODER_DATA_DIR), giving exit 2 before any docker call; the Task 2 harness proves a `:` in CODER_DATA_DIR exits 2 |
| T-dgr-06 | Denial of service | push-templates.sh aborting under set -e on an unwritable, auto-created asset folder | medium | mitigate | `-w` check plus a guarded `cp`, so failures become WARN and pushes of the other templates continue (Task 2) |
| T-dgr-07 | Elevation / Information disclosure | Executor touching the real `.env`, stack or volumes during tests | medium | mitigate | All runtime tests run script copies in `mktemp -d` trees without `.env`, behind a fake `docker` shim; compose is only rendered (`config`) with `--env-file /dev/null` or `.env.example`; up/pull/push-templates/update-coder (except `--help`) are forbidden |
| T-dgr-08 | Denial of service | Coder data on `/usr` (the user's initial idea) overwritten or dropped by OS upgrades or immutable-/usr distros | medium | mitigate | README "Why not /usr" recommends /srv/coder; check-host.sh warns `under /usr` for CODER_DATA_DIR, data-root and containerd root |
| T-dgr-SC | Tampering | Package/image installs | low | accept | No npm/pip/cargo installs and no new runtime images. The only tool image used is the already-present `koalaman/shellcheck:stable` for static checks, so the package-legitimacy gate does not apply |
</threat_model>

<verification>
Run from the repo root after all three tasks (each command is also part of a task gate):
- `bash -n` on scripts/backup.sh, scripts/restore.sh, scripts/backup-to-s3.sh, scripts/push-templates.sh, scripts/update-coder.sh, scripts/check-host.sh, all rc 0.
- `docker run --rm -v "$PWD":/mnt koalaman/shellcheck:stable scripts/backup.sh scripts/restore.sh scripts/backup-to-s3.sh scripts/push-templates.sh scripts/update-coder.sh scripts/check-host.sh`, rc 0.
- `env -u CODER_DATA_DIR -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR docker compose --env-file /dev/null config` is byte-identical to the f07ecf1 rendering (Task 1 gate).
- `env -u BBJ_ASSETS_PATH -u CODER_PG_DATA_DIR CODER_DATA_DIR=/srv/coder docker compose --env-file /dev/null config` shows `source: /srv/coder/bbj-assets` and `source: coder_pgdata`.
- `git diff --stat f07ecf1acddaaa8ed31c7db0f67a10c52d61142e -- templates` is empty; the compose.yaml `image:` line is unchanged; `git status` shows no stray files (temp trees live under `mktemp -d` and are removed).
</verification>

<success_criteria>
- A new host can set `CODER_DATA_DIR=/srv/coder` plus Docker data-root (and containerd root) and end up with the database, workspace homes, Claude volumes, images, dumps, S3 staging and BBj assets all on the data volume. This follows the README alone, with no template change.
- Existing hosts that do nothing see identical compose output and identical script paths.
- check-host.sh gives a clear OK/WARN/ERROR verdict with exit codes 0/1/2. update-coder.sh surfaces it without ever blocking an upgrade.
- 4 atomic commits (feat tracer, feat expansion, feat check-host, docs README) with the `quick-261220-dgr` prefix and the Co-Authored-By trailer. Nothing pushed, `.env` untouched.
</success_criteria>

<output>
Create `.planning/quick/261220-dgr-configurable-coder-data-dir-data-volume-/261220-dgr-SUMMARY.md` when done. Record: the resolution contract as implemented, the push-templates behaviour change for hosts with neither variable set, the 3 pre-existing shellcheck fixes in backup-to-s3.sh, the containerd-root addition (research-derived), and the live gate left for the operator (check-host on the Linux host + migration on a non-critical host first).
</output>
