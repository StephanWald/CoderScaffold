#!/usr/bin/env bash
# scripts/push-templates.sh — Login-aware bulk push of all workspace templates under templates/
#
# Usage: ./scripts/push-templates.sh
#
# Reads CODER_ACCESS_URL and CODER_SESSION_TOKEN from .env (if present).
# The BBj asset folder (certificate.bls + playback.properties) is BBJ_ASSETS_PATH, or else
# CODER_DATA_DIR/bbj-assets, or else ./bbj-assets. The BBj download cache is BBJ_CACHE_PATH, or
# else CODER_DATA_DIR/bbj-cache, or else ./bbj-cache.
#
# bbj-services: before pushing, the script refreshes <cache>/versions.json (scripts/bbj-versions.sh,
# which downloads no jar) and snapshots it into templates/bbj-services/bbj-versions.json, which
# feeds the template's BBj version dropdown (the parameter form can only read pushed template
# files). BBJ_MIN_VERSION (NN.NN) is passed as the template variable bbj_min_version.
# If an active Coder session is already detected via `coder whoami`, login is skipped.
# If not authenticated, the script runs `coder login` using CODER_ACCESS_URL (url, optional)
# and CODER_SESSION_TOKEN (--token, optional). When no token is set, login requires a TTY
# (interactive browser/token prompt); schedulers should always set CODER_SESSION_TOKEN.
#
# Pushes every subdirectory of templates/ that contains at least one *.tf file via
# `coder templates push <name> --directory <dir> --yes`. A failure on one template does
# NOT abort the rest — the loop continues and the script exits 1 at the end, naming every
# failed template.
#
# Lockfile guard: before pushing, each template dir is checked for a committed
# .terraform.lock.hcl. A missing lockfile triggers a loud warn plus a dockerized
# `terraform init` + `providers lock` auto-generation attempt (three platforms:
# linux_amd64, linux_arm64, darwin_arm64). If the docker binary is missing or
# generation fails, the guard warns and the push proceeds anyway — a lockfile
# problem never causes a non-zero exit or blocks a push.
#
# LIVE VERIFICATION DEFERRED — see note below.
#
# Exit codes:
#   0  — all found templates pushed successfully (or no template dirs found — clean skip)
#   1  — coder binary missing on PATH; OR one or more template pushes failed
set -euo pipefail

# ---------------------------------------------------------------------------
# LIVE VERIFICATION DEFERRED
#
# The coder CLI is NOT installed in this dev environment and there is no running
# Coder server reachable from here. Static checks (bash -n, shellcheck) have been
# performed. LIVE verification (auth flow + actual template push against a real Coder
# server) is DEFERRED to an environment that has the coder CLI installed and a running
# Coder server. Per project memory: "Infra needs a live deploy gate."
#
# The ensure_template_lockfile guard's dockerized generation path was spot-checked
# in isolation (deliberately-removed lockfile regenerated, .terraform cleaned up).
# The full script (auth + push, including the guard invoked inline in the loop)
# remains part of the same LIVE VERIFICATION DEFERRED scope above.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Path resolution — works correctly when called via an absolute path from cron
# (cron runs with cwd=/; $PWD-relative resolution would fail)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ---------------------------------------------------------------------------
# Source .env — canonical set -a pattern (safe on values with spaces or $)
# Do NOT use: export $(cat .env | xargs)
# Only CODER_ACCESS_URL and CODER_SESSION_TOKEN are relevant here; Postgres vars
# are intentionally not given defaults — this script does not touch the database.
# ---------------------------------------------------------------------------
ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
else
  echo "WARN: .env not found at ${ENV_FILE}; continuing without it" >&2
fi

# Change to project root so templates/<dir> relative paths resolve consistently
cd "${PROJECT_ROOT}"

# ---------------------------------------------------------------------------
# Binary check — fail fast with a clear message if coder is not on PATH
# ---------------------------------------------------------------------------
if ! command -v coder >/dev/null 2>&1; then
  echo "ERROR: coder CLI not found on PATH; install it from https://coder.com/docs/install" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Authentication step
#
# coder whoami exits non-zero when not authenticated (no active session).
# If authenticated, skip login — avoids unnecessary re-authentication.
# ---------------------------------------------------------------------------
if coder whoami >/dev/null 2>&1; then
  echo "Existing Coder session detected (coder whoami succeeded); skipping login."
else
  echo "No active Coder session found; running coder login..."

  # Build login args as a bash array — never word-split into flags via a string.
  # coder login <url> [--token <token>]
  #   url positional: CODER_ACCESS_URL if set (required for non-interactive token path)
  #   --token: CODER_SESSION_TOKEN if set (enables fully non-interactive auth for schedulers)
  login_args=()

  if [[ -n "${CODER_ACCESS_URL:-}" ]]; then
    login_args+=("${CODER_ACCESS_URL}")
  fi

  if [[ -n "${CODER_SESSION_TOKEN:-}" ]]; then
    login_args+=("--token" "${CODER_SESSION_TOKEN}")
  else
    # No token: coder login will launch an interactive browser/token prompt.
    # NOTE: this requires a TTY and will hang or fail in non-interactive environments
    # (cron, CI). Set CODER_SESSION_TOKEN in .env for unattended/scheduled use.
    echo "NOTE: CODER_SESSION_TOKEN not set — interactive coder login requires a TTY." >&2
  fi

  # ${arr[@]+...} guard: a bare "${login_args[@]}" on an empty array aborts under
  # `set -u` on bash 3.2 (macOS). Empty when neither URL nor token is configured.
  if ! coder login ${login_args[@]+"${login_args[@]}"}; then
    echo "ERROR: coder login failed; cannot push templates." >&2
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# BBj asset check — informational only.
#
# The bbj-services image is built from a per-jar context that the provisioner assembles in
# the BBj download cache: the Dockerfile comes from the PUSHED TEMPLATE (nothing is staged
# into the asset folder any more), certificate.bls and playback.properties come from the
# operator's asset folder. Warn-and-continue: this public script must never block pushes of
# the non-BBj templates because of a missing BBj asset.
#
# The folder is derived exactly like compose.yaml's bind source: BBJ_ASSETS_PATH, then
# CODER_DATA_DIR/bbj-assets, then ./bbj-assets. Relative values resolve against the repo
# root because this script has already cd'ed to PROJECT_ROOT.
# ---------------------------------------------------------------------------
ASSETS="${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"
if [[ ! -d "${ASSETS}" ]]; then
  echo "WARN: BBj asset folder (${ASSETS}) does not exist — the bbj-services image build needs certificate.bls and playback.properties in it. Set BBJ_ASSETS_PATH or CODER_DATA_DIR to point it elsewhere." >&2
else
  for _prereq in certificate.bls playback.properties; do
    if [[ ! -f "${ASSETS}/${_prereq}" ]]; then
      echo "WARN: ${ASSETS}/${_prereq} is missing — the bbj-services image build will need it (operator-supplied prerequisite; not staged by this script)." >&2
    fi
  done
fi

# ---------------------------------------------------------------------------
# BBj version snapshot — refresh the host's versions.json and copy it into the
# bbj-services template as bbj-versions.json.
#
# Coder >=2.25 evaluates the workspace-creation form with the dynamic-parameters preview
# engine, which reads only the PUSHED TEMPLATE FILES; it cannot read the provisioner's
# /mnt/bbj-cache mount. The bbj_version dropdown is therefore built from this push-time
# snapshot. (The jar resolution at build time still reads the LIVE versions.json, so new
# builds of an existing version need no push; a newly branched version appears in the
# dropdown only after the next push.)
#
# Logic:
#   1. Resolve the cache dir exactly like compose.yaml (BBJ_CACHE_PATH, then
#      CODER_DATA_DIR/bbj-cache, then ./bbj-cache).
#   2. Run scripts/bbj-versions.sh --cache-dir to refresh versions.json (no jar is
#      downloaded). A failure warns and continues with the existing file.
#   3. When <cache>/versions.json exists and contains "versions", copy it to
#      templates/bbj-services/bbj-versions.json.
#   4. Otherwise remove a stale snapshot and warn: the dropdown falls back to free text.
#   Every branch warns and continues — it never blocks the push of other templates.
# A stale legacy jar-list snapshot (jars.json) from older script versions is removed.
# ---------------------------------------------------------------------------
_snapshot_bbj_versions() {
  local tdir="${PROJECT_ROOT}/templates/bbj-services"
  [[ -d "${tdir}" ]] || return 0

  rm -f "${tdir}/jars.json"

  local cache="${BBJ_CACHE_PATH:-${CODER_DATA_DIR:-.}/bbj-cache}"
  local out
  if [[ -x "${SCRIPT_DIR}/bbj-versions.sh" ]]; then
    if out="$("${SCRIPT_DIR}/bbj-versions.sh" --cache-dir "${cache}")"; then
      printf '%s\n' "${out}" | tail -n 1
    else
      echo "WARN: scripts/bbj-versions.sh failed — continuing with the existing ${cache}/versions.json (if any)." >&2
    fi
  else
    echo "WARN: ${SCRIPT_DIR}/bbj-versions.sh is missing or not executable — skipping the versions.json refresh." >&2
  fi

  # The template re-runs the scraper at workspace start (bbj-index-refresh.sh) when
  # versions.json is older than 5 minutes, so it ships a copy of it (gitignored).
  if cp "${SCRIPT_DIR}/bbj-versions.sh" "${tdir}/bbj-versions.sh"; then
    echo "Staged scripts/bbj-versions.sh -> bbj-services/bbj-versions.sh (start-time index refresh)"
  else
    echo "WARN: could not stage bbj-versions.sh into bbj-services; starts will use the hourly versions.json only." >&2
  fi

  if [[ -f "${cache}/versions.json" ]] && grep -q '"versions"' "${cache}/versions.json"; then
    # The snapshot carries the finished dropdown: "options" (newest first, versions below
    # BBJ_MIN_VERSION dropped, nightly 000 last, labelled) and "default" (stable). The
    # form's dynamic-parameters preview engine does not evaluate the tonumber/regex/sort
    # pipeline the template used to build this list (the dropdown showed only 000), so
    # the template now only reads these two fields.
    if python3 - "${cache}/versions.json" "${tdir}/bbj-versions.json" "${BBJ_MIN_VERSION:-24.00}" <<'PY'
import json, os, sys
src, dst, minv = sys.argv[1:4]
d = json.load(open(src))
vs = d.get("versions", {})
mn = int(minv.replace(".", ""))
order = sorted((k for k in vs if len(k) == 4 and k.isdigit() and int(k) >= mn), reverse=True)
if "000" in vs:
    order.append("000")
rc, st = d.get("rc", ""), d.get("stable", "")
def label(v):
    if v == "000":
        return "Nightly trunk build (000)"
    tag = " (release candidate)" if v == rc else (" (stable)" if v == st else "")
    return "%s.%s%s" % (v[:2], v[2:], tag)
d["options"] = [{"name": label(v), "value": v} for v in order]
d["default"] = st if st in order else (order[0] if order else "000")
with open(dst + ".tmp", "w") as f:
    json.dump(d, f, indent=2)
os.replace(dst + ".tmp", dst)
print(len(order))
PY
    then
      echo "Snapshotted ${cache}/versions.json -> bbj-services/bbj-versions.json (options above; min ${BBJ_MIN_VERSION:-24.00})"
    else
      echo "WARN: could not copy ${cache}/versions.json into the bbj-services template — the version dropdown may be stale." >&2
    fi
  else
    rm -f "${tdir}/bbj-versions.json"
    echo "WARN: ${cache}/versions.json does not exist yet — the bbj-services version dropdown falls back to free text. Create the cache dir (owned by uid 1000) and run scripts/bbj-versions.sh, then push again." >&2
  fi
}

_snapshot_bbj_versions

# ---------------------------------------------------------------------------
# Self-test script staging — copy the canonical scripts/claude-share-selftest.sh
# into each template dir whose Dockerfile COPYs it, so the docker build context
# (which only sees the template dir) can bake it at /usr/local/bin.
#
# The staged per-template copies are gitignored (templates/*/claude-share-selftest.sh)
# and rebuilt on every push — the single reviewed source of truth stays at
# scripts/. Templates are auto-scoped by grepping each Dockerfile for the
# literal filename: only templates wired with the COPY are staged (bbj-services
# never is). Each template's docker_image triggers hash the staged copy
# (try(filesha1(...))), so a refreshed copy forces an image rebuild on the next
# workspace start.
#
# Warn-and-continue philosophy (WR-03): a missing canonical script must never
# block a push — emit a WARN and return 0.
# ---------------------------------------------------------------------------
_stage_selftest_script() {
  local src="${PROJECT_ROOT}/scripts/claude-share-selftest.sh"
  local staged_count=0

  if [[ ! -f "${src}" ]]; then
    echo "WARN: ${src} not found — skipping self-test script staging (templates that COPY it will fail their image build until it is restored)." >&2
    return 0
  fi

  for _dir in "${PROJECT_ROOT}"/templates/*/; do
    [[ -f "${_dir}Dockerfile" ]] || continue
    if grep -q 'claude-share-selftest\.sh' "${_dir}Dockerfile"; then
      local tname
      tname="$(basename "${_dir%/}")"
      if cp "${src}" "${_dir}claude-share-selftest.sh"; then
        staged_count=$((staged_count + 1))
      else
        echo "WARN: could not stage claude-share-selftest.sh into ${tname}/ — its image build may fail; continuing." >&2
      fi
    fi
  done

  if [[ "${staged_count}" -gt 0 ]]; then
    echo "claude-share-selftest.sh staged: ${staged_count} template dir(s) updated"
  fi
}

_stage_selftest_script

# ---------------------------------------------------------------------------
# Lockfile guard — ensure_template_lockfile
#
# Coder cannot cache providers for a template push whose directory lacks a
# committed .terraform.lock.hcl ("No .terraform.lock.hcl file found" warning
# from `coder templates push`). This guard is advisory only and NEVER blocks
# a push: it warns loudly to stderr and attempts a dockerized `terraform init`
# + `providers lock` (linux_amd64, linux_arm64, darwin_arm64) to regenerate
# the missing file. If docker is unavailable, or either dockerized step fails,
# it warns and returns 0 so the push proceeds without a lockfile. The
# .terraform/ provider/module cache created by init is always removed before
# returning — it must never be uploaded as part of a template push. Any
# lockfile this function generates is deliberately left as untracked git
# drift on the host; that is the intended nudge for the operator to commit it.
# ---------------------------------------------------------------------------
ensure_template_lockfile() {
  local dir="${1%/}"
  local name
  name="$(basename "${dir}")"

  if [[ -f "${dir}/.terraform.lock.hcl" ]]; then
    return 0
  fi

  echo "WARN: ${name} has no committed .terraform.lock.hcl — Coder will be unable to cache providers without one. Attempting to auto-generate; if successful, COMMIT the generated lockfile to git." >&2

  if ! command -v docker >/dev/null 2>&1; then
    echo "WARN: docker not found on PATH — cannot auto-generate a lockfile for ${name}; pushing without one." >&2
    return 0
  fi

  echo "Generating .terraform.lock.hcl for ${name} via dockerized terraform (this may take a minute)..."

  if ! docker run --rm --user "$(id -u):$(id -g)" -v "${dir}:/tf" -w /tf hashicorp/terraform:1.17.3 init -backend=false -input=false; then
    echo "WARN: dockerized 'terraform init' failed for ${name} — cannot generate a lockfile; pushing without one." >&2
    rm -rf "${dir}/.terraform"
    return 0
  fi

  if ! docker run --rm --user "$(id -u):$(id -g)" -v "${dir}:/tf" -w /tf hashicorp/terraform:1.17.3 providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_arm64; then
    echo "WARN: dockerized 'terraform providers lock' failed for ${name} — cannot generate a lockfile; pushing without one." >&2
    rm -rf "${dir}/.terraform"
    return 0
  fi

  rm -rf "${dir}/.terraform"
  echo "NOTE: generated ${dir}/.terraform.lock.hcl for ${name} — please commit it to git."
  return 0
}

# ---------------------------------------------------------------------------
# Discover and push all templates
#
# Loop over immediate subdirectories of templates/.
# Use compgen to test for .tf files — nullglob-safe and avoids modifying
# global shell options (shopt -s nullglob would affect the whole script).
# compgen -G returns exit 0 if any match is found, non-zero if none.
# ---------------------------------------------------------------------------
# The host's docker group GID for the templates' docker_group_id (DOCKER_GROUP_ID in .env or the environment
# wins). Taken from the group, not from the socket: the socket's group is what a bad chgrp changes.
if [[ -z "${DOCKER_GROUP_ID:-}" ]]; then
  DOCKER_GROUP_ID=$(getent group docker 2>/dev/null | cut -d: -f3 || true)
fi
DOCKER_GROUP_ID=${DOCKER_GROUP_ID:-}
if [[ -n "${DOCKER_GROUP_ID}" ]]; then
  echo "docker_group_id=${DOCKER_GROUP_ID} (the host's docker group)"
  sock_gid=$(stat -c '%g' /var/run/docker.sock 2>/dev/null || true)
  if [[ -n "${sock_gid}" && "${sock_gid}" != "${DOCKER_GROUP_ID}" ]]; then
    echo "WARN: /var/run/docker.sock has group ${sock_gid}, not the docker group ${DOCKER_GROUP_ID}; restore it with: sudo chgrp docker /var/run/docker.sock" >&2
  fi
else
  echo "WARN: no docker group on this host and DOCKER_GROUP_ID unset; the templates keep their docker_group_id default" >&2
fi

failed=()   # names of templates that failed to push
pushed=()   # names of templates successfully pushed
found_any=0 # becomes 1 when at least one subdir with a .tf file is found

for dir in "${PROJECT_ROOT}"/templates/*/; do
  # Guard: skip if dir does not exist (handles the no-match literal-glob case,
  # where the unmatched glob is left verbatim as templates/*/)
  [[ -d "${dir}" ]] || continue

  # Strip trailing slash; get basename for the template name
  name="$(basename "${dir%/}")"

  # Skip the directory if it contains no *.tf files
  # compgen -G prints matching paths and exits 0 on any match; >/dev/null suppresses output
  if ! compgen -G "${dir}*.tf" >/dev/null 2>&1; then
    echo "Skipping ${name}: no .tf files found in ${dir}"
    continue
  fi

  found_any=1
  echo "Pushing template: ${name} (from ${dir%/})"

  # Lockfile guard: warns + attempts dockerized auto-generation if missing.
  # Always returns 0 — a lockfile problem never blocks a push (see function
  # comment above for details).
  ensure_template_lockfile "${dir}"

  # Base push args. Seeded with --directory/--yes so the array is never empty
  # (a bare "${arr[@]}" on an empty array aborts under `set -u` on bash 3.2 / macOS).
  #   --yes: skips the interactive confirmation prompt (required for scripted use).
  #   --directory: path to the template directory (no trailing slash).
  push_args=("--directory" "${dir%/}" "--yes")

  # Per-template Terraform variables (Coder "template variables"). Some templates
  # need admin-level values supplied at push time; without them the template's
  # `variable` block defaults apply. bbj-services bakes the BLS license server into
  # the image at build time via var.bbj_license_server — if it is NOT passed here,
  # the image builds with an EMPTY BLS server and BBjServices reports "No license
  # servers are configured" at runtime. Source it from .env (BBJ_LICENSE_SERVER).
  # docker_group_id: the group the workspace user gets for the mounted /var/run/docker.sock. The template default
  # (999) is wrong on hosts whose docker group has another GID, and a workspace without access tends to "fix" it
  # with `sudo chgrp docker /var/run/docker.sock`, which changes the HOST socket (it is a bind mount) to the
  # container's docker GID and locks out the Coder server and the host's docker group. So pass the host's value.
  if [[ -n "${DOCKER_GROUP_ID}" ]] && grep -q 'variable "docker_group_id"' "${dir%/}"/*.tf 2>/dev/null; then
    push_args+=("--variable" "docker_group_id=${DOCKER_GROUP_ID}")
  fi

  case "${name}" in
    bbj-services)
      if [[ -n "${BBJ_LICENSE_SERVER:-}" ]]; then
        push_args+=("--variable" "bbj_license_server=${BBJ_LICENSE_SERVER}")
      else
        echo "WARN: BBJ_LICENSE_SERVER is not set in .env — ${name} will build with an EMPTY BLS server; BBjServices will report 'No license servers are configured' at runtime." >&2
      fi
      # Oldest BBj version offered in the version dropdown (NN.NN); the template default is 24.00.
      if [[ -n "${BBJ_MIN_VERSION:-}" ]]; then
        push_args+=("--variable" "bbj_min_version=${BBJ_MIN_VERSION}")
      fi
      ;;
  esac

  # Do NOT abort the loop on failure (set -e is active; wrap in if/else).
  if coder templates push "${name}" "${push_args[@]}"; then
    pushed+=("${name}")
  else
    echo "WARN: Failed to push template: ${name}" >&2
    failed+=("${name}")
  fi
done

# ---------------------------------------------------------------------------
# Handle no-template case — clean exit, not an error
# ---------------------------------------------------------------------------
if [[ "${found_any}" -eq 0 ]]; then
  echo "No template directories with .tf files found under ${PROJECT_ROOT}/templates/; nothing to push."
  exit 0
fi

# ---------------------------------------------------------------------------
# Summary — human-readable + parseable line for schedulers (mirrors backup.sh)
# ---------------------------------------------------------------------------
echo ""
echo "Template push complete."
echo "  Pushed (${#pushed[@]}): ${pushed[*]:-none}"
echo "  Failed (${#failed[@]}): ${failed[*]:-none}"
echo ""
# Parseable summary line (readable by external schedulers or CI output parsers)
echo "TEMPLATES_PUSHED=${#pushed[@]} TEMPLATES_FAILED=${#failed[@]}"

if [[ "${#failed[@]}" -gt 0 ]]; then
  echo "ERROR: failed templates: ${failed[*]}" >&2
  exit 1
fi

exit 0
