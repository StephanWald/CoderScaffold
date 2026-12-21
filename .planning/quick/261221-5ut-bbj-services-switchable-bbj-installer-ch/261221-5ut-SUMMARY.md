---
phase: quick-261221-5ut
plan: 01
subsystem: bbj-services template, host scripts
tags: [bbj, coder, terraform, cache, shell]
requires: []
provides:
  - scripts/bbj-versions.sh (builds index -> versions.json)
  - templates/bbj-services/bbj-fetch.sh (probe / fetch / pin)
  - scripts/bbj-cache-cleanup.sh (weekly cache cleanup)
  - bbj-services bbj_version + bbj_variant mutable parameters
affects: [templates/bbj-services, scripts/push-templates.sh, compose.yaml, .env.example, README.md]
tech-stack:
  added: []
  patterns:
    - "mkdir lock + temp file + rename + completion marker for a once-only shared download"
    - "push-time snapshot for the dynamic-parameters form, live file for build-time resolution"
    - "per-workspace pin so stop builds never re-resolve"
key-files:
  created:
    - scripts/bbj-versions.sh
    - scripts/bbj-cache-cleanup.sh
    - templates/bbj-services/bbj-fetch.sh
  modified:
    - templates/bbj-services/main.tf
    - templates/bbj-services/Dockerfile
    - scripts/push-templates.sh
    - compose.yaml
    - .env.example
    - .gitignore
    - README.md
    - templates/bbj-services/README.md
decisions:
  - "kreuzwerker/docker 4.7.0 does not touch build.context at plan time (checked at tag v4.7.0, resource_docker_image.go: plain ForceNew string; the directory is opened in Create only), so the fetch step may create the context at apply time"
  - "Stop-path pin: pins/<workspace-id> is written after every successful build; stop and delete builds reuse it so no download or rebuild happens during an autostop. Residual risk: a stop with a missing pin AND a moved version fails (context missing); the next start recovers"
  - "CH-6 'used recently' for current jars = 90 days (--keep-current-days); any jar used in the last 14 days (--keep-days) is kept"
  - "Defaults: version = the snapshot's stable version (else first option, else 000); variant = BBjBaristaDemos"
  - "keep_locally = false on docker_image (moving versions would otherwise pile up multi-GB images); the first replacement after the update still keeps the old image once"
  - "Context path = ctx/<jar-stem>-<first 12 hex of the Dockerfile sha1>/ ; Dockerfile comes from the pushed template, certificate.bls + playback.properties from /mnt/bbj-assets"
  - "Unresolvable jar fails loudly in the fetch step at apply time, never as a plan-time precondition"
metrics:
  duration: "about 1h (single session)"
  completed: "2026-12-21"
status: complete
actuals:
  tokens: 32000
  tasks: 3
  commits: 3
plan_head_before: b2e2595f02cf130b1b1eee80379645c6a7442903
plan_head_after: 49576da54dd49d58e698b53839e0b7f1c0ae1330
---

# Phase quick-261221-5ut Plan 01: Switchable BBj versions for bbj-services Summary

The bbj-services workspace now picks a BBj version (nightly 000 or any cloud version, release candidate and stable marked) and a variant through mutable parameters. Each start resolves the newest jar of that version, downloads it once into a shared host cache, and rebuilds the image only when the resolved jar name changed.

## Commits (not pushed)

| Task | Commit | Content |
|------|--------|---------|
| 1 (tracer) | 19c75f9 | `scripts/bbj-versions.sh`, `templates/bbj-services/bbj-fetch.sh`, rw cache mount in `compose.yaml`, `.env.example`, `.gitignore` |
| 2 | e4eef0c | `main.tf` rewiring, Dockerfile (comment-only), `push-templates.sh` |
| 3 | 49576da | `scripts/bbj-cache-cleanup.sh`, `README.md`, `templates/bbj-services/README.md` |

## Verification that ran (all against ghcr.io/coder/coder:v2.34.6, because v2.39.7 cannot be pulled from this machine: "denied"; same Alpine/busybox base, uid 1000)

- Static: `bash -n` on all bash scripts; shellcheck v0.12.0 clean on `bbj-versions.sh`, `bbj-cache-cleanup.sh`, `push-templates.sh` and (`--shell=sh`) `bbj-fetch.sh`; busybox `sh -n bbj-fetch.sh` inside the coder image; `terraform fmt -check` and `validate` in hashicorp/terraform:1.17.3; `.terraform.lock.hcl` unchanged (`terraform_data` is built in).
- Live scraper (index page, 277924 bytes): exit 0, 93 versions, rc 2610, stable 2603, nightly 000 present, 2400 present, all three variants for 2610. The first `BBjBaristaAddonDemos000_` option of an independent curl+awk pass equals `versions["000"]["BBjBaristaAddonDemos"]["jar"]` (`BBjBaristaAddonDemos000_12-20-2026_1223.jar`). Failure paths (missing file, legacy-only page, single-version page) all exit 2 with the previous `versions.json` byte-identical; a truncated body (wrong Content-Length) is rejected by curl itself (error 18) and also exits 2.
- Live probe in the coder image, HEAD only: `BBJ_PROBE jar=BBj2603_12-02-2026_1248.jar host=<cloudfront host> bytes=1371469966`; output contains no `Policy=` / `Signature=`. No full jar was downloaded anywhere.
- Fetch harness (nginx fake CGI + CDN, 20 MB file, `limit_rate 4m`, runner = coder image as uid 1000): HARNESS_OK. Concurrent fetches -> exactly 1 GET; third fetch `cache=hit` with no CGI POST and no GET; context holds exactly 4 files and the jar shares the inode with `jars/<jar>`; junk in the context is removed; dead-owner lock recovered and re-downloaded; failed resolve (404 CGI) exits 2 and leaves no jar/marker/lock/part/context; `../evil.jar`, empty, `a;b.jar`, context outside the cache, context with `..` all exit 1; pin written, bad workspace id warns and exits 0.
- Plan-level jar selection (4 scenarios, fixture cache + snapshot, `terraform plan -refresh=false`): s1 start live+pin -> `BBjBaristaDemos2603_12-02-2026_1248.jar`; s2 start without live -> pin `..._11-15-2026_1000.jar`; s3 start without live and pin -> snapshot `..._11-01-2026_0900.jar`; s4 stop with live+pin -> pin `..._11-15-2026_1000.jar`. The planned dropdown was `26.10 (release candidate)`, `26.03 (stable)`, `Nightly trunk build (000)` (default 2603), both parameters mutable, and the `coder_metadata` items showed version label, variant, build, date and source. Fixture snapshot, `.terraform` and plan file were removed afterwards.
- Offline plan needed these dummy env vars (no others): `CODER_WORKSPACE_ID`, `CODER_WORKSPACE_TRANSITION`, `CODER_WORKSPACE_NAME`, `CODER_WORKSPACE_OWNER`, `CODER_WORKSPACE_OWNER_NAME`, `CODER_WORKSPACE_OWNER_ID`, `CODER_WORKSPACE_OWNER_EMAIL`, `CODER_URL`, plus `HOME=/tmp`, the docker socket mount and `--user $(id -u):$(id -g)`.
- Cleanup harness (fixture cache with `touch -t` ages, a real temporary docker volume): CLEANUP_HARNESS_OK. Dry run leaves the `find | sort` listing unchanged and reports the planned removals; the real run removes exactly the expected set (3 jars = 1200 bytes, 3 contexts, 1 pin, 2 tmp/lock entries); with `versions.json` deleted it exits 2 and evicts no jar; `/` and a missing dir exit 1; the temporary volume is gone afterwards.
- `push-templates.sh` end to end with a stub `coder` binary: snapshot written (93 versions), `--variable bbj_min_version=25.00` passed, and with an unusable cache dir it warns, removes the stale snapshot and continues.
- Invariants: `/mnt/bbj-assets` mount still `:ro` (grep gate); Dockerfile diff is comment-only (no non-comment +/- lines, no `--mount` instruction); coder image reference in `compose.yaml` untouched; `docker compose config` valid.

## Deviations from Plan

None - the plan was executed as written.

Minor implementation notes (no behavior change against the plan): `bbj-versions.sh` and `bbj-fetch.sh` carry `# shellcheck disable=SC2329` on their EXIT-trap `cleanup` functions, and the fetch script's `stage_copy` uses an if/return instead of `A && B || C` (both only to keep shellcheck at zero findings). The cleanup script tracks removed locks and evicted jars in temp lists so `--dry-run` predicts the real run exactly.

## Known Stubs

None.

## Threat Flags

None. The new surfaces are the ones in the plan's threat model (rw cache mount, signed-URL download, jar names from a scraped page); the mitigations are implemented as specified (strict jar-name charset in scraper and fetch script, ctx must be a single directory under the cache ctx dir, size check against the HEAD content-length, signed URL never printed, path guards in cleanup).

## Deferred / needs live verification

- The live gate from the plan (operator, on the host): the first real download + image build, restart cache hit, version switch, second workspace hit, stop without rebuild. Not run here (no deploy by instruction).
- The hard-link path was verified on a Docker Desktop bind mount; the host's ext4 will behave the same, and the script falls back to a copy with a warning if `ln` fails.
- The Coder dynamic-parameters preview of the new `dynamic "option"` block was verified through `terraform plan` (provider-level), not through a pushed template in a live Coder server.

## Operator steps on the host (for the orchestrator)

1. Create the cache dir owned by uid 1000 (path = `BBJ_CACHE_PATH`, else `$CODER_DATA_DIR/bbj-cache`; on the prod host `/srv/coder/bbj-cache`):
   `sudo install -d -o 1000 -g 1000 -m 755 /srv/coder/bbj-cache`
2. `.env`: nothing is required (default path follows `CODER_DATA_DIR`). Optional: `BBJ_CACHE_PATH=...` and `BBJ_MIN_VERSION=24.00`. An old uncommented `BBJ_ASSETS_PATH` line keeps winning, as before. The asset folder only needs `certificate.bls` and `playback.properties` now.
3. `git pull` on the host, then run once by hand as uid 1000 (e.g. `sudo -u ubuntu`) or root: `/opt/coder/scripts/bbj-versions.sh`.
4. Cron lines (as the cache owner, or root):
   `7 * * * * /opt/coder/scripts/bbj-versions.sh >> /var/log/coder-bbj-versions.log 2>&1`
   `30 3 * * 0 /opt/coder/scripts/bbj-cache-cleanup.sh >> /var/log/coder-bbj-cache-cleanup.log 2>&1`
5. Recreate the server with the new mount: `docker compose up -d coder` (compose.yaml gained the `/mnt/bbj-cache` read-write mount; the image reference is unchanged).
6. Push templates: `./scripts/push-templates.sh` (refreshes + snapshots `versions.json`, passes `bbj_min_version` when set). Existing workspaces were created with the old `bbj_installer` parameter, which no longer exists: they must be updated to the new template version (dashboard "Update", or `coder update <workspace>`), which asks for `bbj_version` (default stable) and `bbj_variant` (default BBjBaristaDemos); the image is rebuilt once. This is expected Coder behavior for new parameters and was not tested live.
7. Check: create a bbj-services workspace on `26.03 (stable)`; the build log shows `BBJ_FETCH ... cache=downloaded`, a restart shows `cache=hit`, and the workspace page lists the BBj build metadata.

## Self-Check: PASSED

- Files: `scripts/bbj-versions.sh`, `scripts/bbj-cache-cleanup.sh`, `templates/bbj-services/bbj-fetch.sh` found.
- Commits 19c75f9, e4eef0c, 49576da are ancestors of HEAD; `git rev-list --count b2e2595..HEAD` = 3 (matches `commits: 3`).
