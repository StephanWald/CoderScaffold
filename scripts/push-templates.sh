#!/usr/bin/env bash
# scripts/push-templates.sh — Login-aware bulk push of all workspace templates under templates/
#
# Usage: ./scripts/push-templates.sh
#
# Reads CODER_ACCESS_URL and CODER_SESSION_TOKEN from .env (if present).
# The BBj asset folder is BBJ_ASSETS_PATH, or else CODER_DATA_DIR/bbj-assets, or else ./bbj-assets.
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
# Dockerfile asset staging — copy templates/bbj-services/Dockerfile into
# the BBj asset folder (see ASSETS below) so every push refreshes the staged copy.
#
# WHY THIS IS NECESSARY:
# The bbj-services workspace image is docker-built with var.bbj_context_path
# (the operator asset folder, bind-mounted at /mnt/bbj-assets) as the BUILD
# CONTEXT, using the Dockerfile INSIDE that folder — not the repo copy. If the
# staged copy drifts from the repo copy (e.g. an operator once ran a manual
# `cp` and never re-copied after subsequent commits), the image is silently
# built from the stale staged Dockerfile even though the repo version is current.
# The template's `dockerfile_sha1 = try(filesha1("${var.bbj_context_path}/Dockerfile"), ...)`
# trigger picks up the refreshed staged copy and forces an image rebuild on the
# next workspace start — no main.tf change needed. Auto-staging keeps the two
# in lockstep.
#
# Warn-and-continue philosophy: unlike the private script (which blocks on
# missing assets), this public script must never block pushes of the non-BBj
# templates due to a missing/unwritable BBj asset folder. All conditions below
# emit a WARN and continue.
#
# The folder is derived exactly like compose.yaml's bind source:
# BBJ_ASSETS_PATH, then CODER_DATA_DIR/bbj-assets, then ./bbj-assets. Relative
# values resolve against the repo root because this script has already cd'ed to
# PROJECT_ROOT, just as compose resolves them against the compose.yaml directory.
# ---------------------------------------------------------------------------
ASSETS="${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"
if [[ ! -d "${ASSETS}" ]]; then
  echo "WARN: BBj asset folder (${ASSETS}) does not exist — skipping Dockerfile asset staging. Set BBJ_ASSETS_PATH or CODER_DATA_DIR to point it elsewhere." >&2
elif [[ ! -w "${ASSETS}" ]]; then
  echo "WARN: BBj asset folder (${ASSETS}) is not writable — skipping Dockerfile asset staging (fix the ownership, or set BBJ_ASSETS_PATH or CODER_DATA_DIR to another folder)." >&2
elif [[ ! -f "${PROJECT_ROOT}/templates/bbj-services/Dockerfile" ]]; then
  echo "WARN: templates/bbj-services/Dockerfile not found — skipping Dockerfile asset staging." >&2
elif ! cp "${PROJECT_ROOT}/templates/bbj-services/Dockerfile" "${ASSETS}/Dockerfile"; then
  echo "WARN: could not copy templates/bbj-services/Dockerfile to ${ASSETS}/Dockerfile — skipping Dockerfile asset staging." >&2
else
  echo "Staged templates/bbj-services/Dockerfile -> ${ASSETS}/Dockerfile"
  # Informational prereq check — never blocking (certificate.bls and playback.properties
  # are operator-supplied; this script does not stage them).
  for _prereq in certificate.bls playback.properties; do
    if [[ ! -f "${ASSETS}/${_prereq}" ]]; then
      echo "WARN: ${ASSETS}/${_prereq} is missing — the bbj-services image build will need it (operator-supplied prerequisite; not staged by this script)." >&2
    fi
  done
fi

# ---------------------------------------------------------------------------
# jars.json staging — snapshot the jar list into each template that references
# jars.json, so Coder's dynamic-parameters preview engine can populate the
# bbj_installer dropdown without needing the /mnt/bbj-assets bind mount.
#
# Coder >=2.25 evaluates parameter HCL against the PUSHED TEMPLATE FILES only;
# it cannot read provisioner-side mounts, so fileset(var.bbj_context_path, "*.jar")
# returns empty in the form and the parameter degrades to a free-text box.
# The sanctioned fix is to snapshot the jar list into a JSON file at push time.
#
# Logic:
#   1. Build a sorted JSON array of the basenames of <BBj asset folder>/*.jar
#      using plain bash (no jq).
#   2. For each template dir whose main.tf contains the literal token "jars.json",
#      write ${dir}jars.json with that array.
#   3. If the BBj asset folder is missing or has no *.jar files: warn, remove any
#      stale jars.json from matching template dirs (so the template falls back to
#      fileset()), and DO NOT block the push.
# ---------------------------------------------------------------------------
_generate_jars_json() {
  # Same expression as ASSETS above (mirrors compose.yaml's bind source).
  local assets="${BBJ_ASSETS_PATH:-${CODER_DATA_DIR:-.}/bbj-assets}"
  local jars_count=0
  local generated_count=0

  # Collect matching template dirs (those whose main.tf references jars.json)
  local matching_dirs=()
  for _dir in "${PROJECT_ROOT}"/templates/*/; do
    [[ -f "${_dir}main.tf" ]] || continue
    if grep -q 'jars\.json' "${_dir}main.tf"; then
      matching_dirs+=("${_dir}")
    fi
  done

  if [[ "${#matching_dirs[@]}" -eq 0 ]]; then
    return 0  # No templates reference jars.json — nothing to do
  fi

  # Build the JSON array using plain bash (no jq)
  # Nullglob-safe: collect into an array, guard against empty glob expansion
  local jar_names=()
  if [[ -d "${assets}" ]]; then
    for _jar in "${assets}"/*.jar; do
      [[ -f "${_jar}" ]] && jar_names+=("$(basename "${_jar}")")
    done
  fi

  if [[ "${#jar_names[@]}" -gt 0 ]]; then
    # Sort the names
    local sorted_names
    sorted_names="$(printf '%s\n' "${jar_names[@]}" | LC_ALL=C sort)"

    # Build JSON array string — escape \ then " for correctness
    local json="["
    local first=1
    while IFS= read -r name; do
      local escaped="${name//\\/\\\\}"
      escaped="${escaped//\"/\\\"}"
      if [[ "${first}" -eq 1 ]]; then
        json="${json}\"${escaped}\""
        first=0
      else
        json="${json},\"${escaped}\""
      fi
    done <<< "${sorted_names}"
    json="${json}]"
    jars_count="${#jar_names[@]}"

    # Write jars.json into each matching template dir
    for _dir in "${matching_dirs[@]}"; do
      local tname
      tname="$(basename "${_dir%/}")"
      printf '%s\n' "${json}" > "${_dir}jars.json"
      echo "Generated ${tname}/jars.json (${jars_count} jar(s))"
      generated_count=$((generated_count + 1))
    done
  else
    # No jars — warn and remove any stale jars.json
    if [[ ! -d "${assets}" ]]; then
      echo "WARN: BBj asset folder (${assets}) does not exist — skipping jars.json generation; the dynamic-parameters form will degrade to free-text for bbj_installer. Set BBJ_ASSETS_PATH or CODER_DATA_DIR to point it elsewhere." >&2
    else
      echo "WARN: BBj asset folder (${assets}) contains no *.jar files — skipping jars.json generation. Set BBJ_ASSETS_PATH or CODER_DATA_DIR to point it elsewhere." >&2
    fi
    for _dir in "${matching_dirs[@]}"; do
      local tname
      tname="$(basename "${_dir%/}")"
      if [[ -f "${_dir}jars.json" ]]; then
        rm -f "${_dir}jars.json"
        echo "Removed stale ${tname}/jars.json (no jars available; template falls back to fileset())" >&2
      fi
    done
  fi

  if [[ "${generated_count}" -gt 0 ]]; then
    echo "jars.json staged: ${generated_count} template dir(s) updated (${jars_count} jar(s) each)"
  fi
}

_generate_jars_json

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
