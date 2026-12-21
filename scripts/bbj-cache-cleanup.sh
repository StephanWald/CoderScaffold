#!/usr/bin/env bash
# scripts/bbj-cache-cleanup.sh — Daily auto-purge of the BBj download cache and Docker build leftovers
#
# Usage: ./scripts/bbj-cache-cleanup.sh [--cache-dir DIR] [--dry-run] [--no-docker]
#                                       [--keep-days N] [--keep-current-days N] [-h|--help]
#
# Frees disk space in the cache that templates/bbj-services/bbj-fetch.sh fills (layout:
# jars/, tmp/, ctx/, pins/ under the cache root, plus versions.json from bbj-versions.sh).
#
# Retention (a jar's "last use" is the mtime of its jars/<jar>.ok marker, which every
# workspace start refreshes):
#   - a jar pinned by a workspace whose container is RUNNING is always kept, and its marker
#     (and build context) is touched, so a workspace that runs for weeks without a restart
#     does not lose its jar;
#   - otherwise a cached jar is KEPT when it was used in the last --keep-days days
#     (default 10), OR when it is the newest build of a version listed in versions.json AND
#     was used in the last --keep-current-days days (default: same as --keep-days, i.e. no
#     extra grace), OR when a download lock exists for it;
#   - every other jar is deleted together with its marker.
# Also removed: tmp/ entries and jar locks older than 24 h (abandoned downloads), orphan
# markers, build contexts (ctx/*) unused for --keep-days days or whose jar is gone (a context
# is recreated on demand; removing it frees the hard-linked space), and pins of deleted
# workspaces (pins/<id> without a Docker volume coder-<id>-home; skipped, with a warning,
# when `docker volume ls` does not work for this user).
# Docker (skip with --no-docker): build cache not used for --keep-days days
# (`docker builder prune --filter until=`) and dangling images (`docker image prune`). Every
# image build copies the 1.4 GB installer jar into a layer, so this is where most of the
# space goes. Tagged images of stopped workspaces are left alone (no surprise rebuilds).
#
# Options:
#   --cache-dir DIR        cache root (default: BBJ_CACHE_PATH, else ${CODER_DATA_DIR:-.}/bbj-cache;
#                          relative paths resolve against the repo root)
#   --dry-run              print every "would remove" and delete nothing
#   --no-docker            do not prune Docker build cache / dangling images
#   --keep-days N          default 10 (env BBJ_CACHE_KEEP_DAYS)
#   --keep-current-days N  default = keep-days (env BBJ_CACHE_KEEP_CURRENT_DAYS)
#   -h, --help             show this help
#
# Safety: the directory must exist, be writable and must not be empty or "/". Only the jars,
# tmp, ctx and pins subdirectories are touched (find -mindepth/-maxdepth, symlinks are never
# followed); rm -rf only ever receives paths built from those subdirectories.
#
# Exit codes:
#   0  — cleanup done
#   1  — config error (bad option, cache dir missing, unwritable or unsafe)
#   2  — versions.json missing or unreadable: jar eviction was skipped (everything else
#        was still cleaned)
#
# The final stdout line is parseable:
#   BBJ_CACHE_CLEANUP removed_jars=<n> freed_bytes=<n> removed_ctx=<n> removed_pins=<n> removed_tmp=<n> kept_running=<n> docker_build_cache=<reclaimed|skipped> docker_dangling_images=<reclaimed|skipped> eviction_skipped=<0|1> dry_run=<0|1>
# Runs on macOS bash 3.2 (BSD tools) and Ubuntu bash 5.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

cd "${PROJECT_ROOT}"

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

CACHE_DIR_OPT=""
DRY_RUN=0
DOCKER_PRUNE=1
KEEP_DAYS="${BBJ_CACHE_KEEP_DAYS:-10}"
KEEP_CURRENT_DAYS="${BBJ_CACHE_KEEP_CURRENT_DAYS:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cache-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --cache-dir needs a value" >&2; exit 1; }
      CACHE_DIR_OPT="$2"; shift 2 ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    --no-docker)
      DOCKER_PRUNE=0; shift ;;
    --keep-days)
      [[ $# -ge 2 ]] || { echo "ERROR: --keep-days needs a value" >&2; exit 1; }
      KEEP_DAYS="$2"; shift 2 ;;
    --keep-current-days)
      [[ $# -ge 2 ]] || { echo "ERROR: --keep-current-days needs a value" >&2; exit 1; }
      KEEP_CURRENT_DAYS="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "ERROR: unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

[[ -n "${KEEP_CURRENT_DAYS}" ]] || KEEP_CURRENT_DAYS="${KEEP_DAYS}"
case "${KEEP_DAYS}" in ""|*[!0-9]*) echo "ERROR: --keep-days must be a non-negative integer" >&2; exit 1 ;; esac
case "${KEEP_CURRENT_DAYS}" in ""|*[!0-9]*) echo "ERROR: --keep-current-days must be a non-negative integer" >&2; exit 1 ;; esac

# Cache dir: --cache-dir > BBJ_CACHE_PATH > ${CODER_DATA_DIR:-.}/bbj-cache (same as compose
# and scripts/bbj-versions.sh).
if [[ -n "${CACHE_DIR_OPT}" ]]; then
  _cd="${CACHE_DIR_OPT}"
elif [[ -n "${BBJ_CACHE_PATH:-}" ]]; then
  _cd="${BBJ_CACHE_PATH}"
else
  _dd="${CODER_DATA_DIR:-.}"
  _cd="${_dd%/}/bbj-cache"
  [[ "${_dd}" == "/" ]] && _cd="/bbj-cache"
fi
case "${_cd}" in
  /*) CACHE_DIR="${_cd}" ;;
  *)  _cd="${_cd#./}"; CACHE_DIR="${PROJECT_ROOT}/${_cd}" ;;
esac
CACHE_DIR="${CACHE_DIR%/}"

# Safety guards.
if [[ -z "${CACHE_DIR}" || "${CACHE_DIR}" == "/" ]]; then
  echo "ERROR: refusing to clean an empty or root cache dir" >&2; exit 1
fi
case "${CACHE_DIR}" in
  *"/../"*|*"/..") echo "ERROR: refusing a cache dir containing '..': ${CACHE_DIR}" >&2; exit 1 ;;
esac
if [[ ! -d "${CACHE_DIR}" ]]; then
  echo "ERROR: cache dir ${CACHE_DIR} does not exist" >&2; exit 1
fi
if [[ ! -w "${CACHE_DIR}" ]]; then
  echo "ERROR: cache dir ${CACHE_DIR} is not writable by $(id -un) (run as uid 1000 or root)" >&2; exit 1
fi
for _sub in jars tmp ctx pins; do
  if [[ -L "${CACHE_DIR}/${_sub}" ]]; then
    echo "ERROR: ${CACHE_DIR}/${_sub} is a symlink; refusing to follow it" >&2; exit 1
  fi
done

JARS="${CACHE_DIR}/jars"
TMPD="${CACHE_DIR}/tmp"
CTXD="${CACHE_DIR}/ctx"
PINS="${CACHE_DIR}/pins"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bbj-cleanup.XXXXXX")"
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup_work() { rm -rf "${WORK}"; }
trap cleanup_work EXIT
EVICTED="${WORK}/evicted.txt"
LOCKS_GONE="${WORK}/locks-gone.txt"
CURRENT="${WORK}/current.txt"
IN_USE="${WORK}/in-use.txt"
: > "${IN_USE}"
: > "${EVICTED}"
: > "${LOCKS_GONE}"
: > "${CURRENT}"

removed_jars=0
freed_bytes=0
removed_ctx=0
removed_pins=0
removed_tmp=0
kept_running=0
docker_build_cache=skipped
docker_dangling_images=skipped
eviction_skipped=0
EXIT_CODE=0

# remove_path <path> — the only place that deletes. Paths are built from the four subdirs.
remove_path() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "would remove: $1"
  else
    rm -rf -- "$1"
    echo "removed: $1"
  fi
}

# older_than <path> <minutes> / used_within <path> <minutes> (mtime based; GNU and BSD find)
older_than() { [[ -n "$(find "$1" -maxdepth 0 -mmin "+$2" 2>/dev/null)" ]]; }
used_within() { [[ -n "$(find "$1" -maxdepth 0 -mmin "-$2" 2>/dev/null)" ]]; }

file_size() { wc -c < "$1" | tr -d '[:space:]'; }

KEEP_MIN=$((KEEP_DAYS * 1440))
KEEP_CURRENT_MIN=$((KEEP_CURRENT_DAYS * 1440))

# ---------------------------------------------------------------------------
# Current set: every jar name in versions.json
# ---------------------------------------------------------------------------
VERSIONS_JSON="${CACHE_DIR}/versions.json"
if [[ -r "${VERSIONS_JSON}" ]]; then
  grep -o '"[A-Za-z0-9._-]*\.jar"' "${VERSIONS_JSON}" 2>/dev/null | tr -d '"' | LC_ALL=C sort -u > "${CURRENT}" || true
fi
if [[ ! -s "${CURRENT}" ]]; then
  echo "WARN: ${VERSIONS_JSON} is missing, unreadable or lists no jars: skipping jar eviction (run scripts/bbj-versions.sh)" >&2
  eviction_skipped=1
  EXIT_CODE=2
fi

# ---------------------------------------------------------------------------
# (0) jars of RUNNING workspaces: always kept, and their last use refreshed
#     (Coder labels every workspace container with coder.workspace_id; pins/<id> holds the
#     jar of the image last built for that workspace)
# ---------------------------------------------------------------------------
if [[ -d "${PINS}" ]] && command -v docker >/dev/null 2>&1 \
   && docker ps --filter label=coder.workspace_id --format '{{.Label "coder.workspace_id"}}' > "${WORK}/running.txt" 2>/dev/null; then
  while IFS= read -r _id; do
    case "${_id}" in ""|*[!A-Za-z0-9-]*) continue ;; esac
    [[ -f "${PINS}/${_id}" && ! -L "${PINS}/${_id}" ]] || continue
    _pj="$(tr -d '[:space:]' < "${PINS}/${_id}")"
    case "${_pj}" in ""|*/*|.*) continue ;; esac
    [[ -f "${JARS}/${_pj}" ]] || continue
    grep -Fxq -- "${_pj}" "${IN_USE}" && continue
    printf '%s\n' "${_pj}" >> "${IN_USE}"
    kept_running=$((kept_running + 1))
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      [[ -f "${JARS}/${_pj}.ok" ]] && touch "${JARS}/${_pj}.ok"
      for _c in "${CTXD}/${_pj%.jar}"-*; do
        [[ -d "${_c}" && ! -L "${_c}" ]] && touch "${_c}"
      done
    fi
    echo "in use by a running workspace: ${_pj}"
  done < "${WORK}/running.txt"
fi

# ---------------------------------------------------------------------------
# (1) tmp/ entries older than 24 h
# ---------------------------------------------------------------------------
if [[ -d "${TMPD}" ]]; then
  while IFS= read -r _p; do
    [[ -n "${_p}" ]] || continue
    remove_path "${_p}"
    removed_tmp=$((removed_tmp + 1))
  done < <(find "${TMPD}" -mindepth 1 -maxdepth 1 \( -type f -o -type d \) -mmin +1440 2>/dev/null)
fi

# ---------------------------------------------------------------------------
# (2) jar lock dirs older than 24 h
# ---------------------------------------------------------------------------
if [[ -d "${JARS}" ]]; then
  while IFS= read -r _p; do
    [[ -n "${_p}" ]] || continue
    remove_path "${_p}"
    _lname="${_p##*/}"
    printf '%s\n' "${_lname%.lock}" >> "${LOCKS_GONE}"
    removed_tmp=$((removed_tmp + 1))
  done < <(find "${JARS}" -mindepth 1 -maxdepth 1 -type d -name '*.lock' -mmin +1440 2>/dev/null)
fi

# ---------------------------------------------------------------------------
# (3) jar eviction
# ---------------------------------------------------------------------------
if [[ -d "${JARS}" && "${eviction_skipped}" -eq 0 ]]; then
  for _jar in "${JARS}"/*.jar; do
    [[ -f "${_jar}" && ! -L "${_jar}" ]] || continue
    _name="${_jar##*/}"
    _ok="${JARS}/${_name}.ok"

    # a download lock means a fetch is in progress (or recent): never touch the jar
    # (a stale lock removed in step 2 no longer counts; LOCKS_GONE keeps --dry-run faithful)
    if [[ -d "${JARS}/${_name}.lock" ]] && ! grep -Fxq -- "${_name}" "${LOCKS_GONE}"; then
      continue
    fi

    # pinned by a running workspace (step 0)
    if grep -Fxq -- "${_name}" "${IN_USE}"; then
      continue
    fi

    _evict=0
    if [[ ! -f "${_ok}" ]]; then
      # no completion marker: an abandoned partial once it is older than 24 h
      if older_than "${_jar}" 1440; then _evict=1; fi
    elif used_within "${_ok}" "${KEEP_MIN}"; then
      _evict=0
    elif grep -Fxq -- "${_name}" "${CURRENT}" && used_within "${_ok}" "${KEEP_CURRENT_MIN}"; then
      _evict=0
    else
      _evict=1
    fi

    if [[ "${_evict}" -eq 1 ]]; then
      _sz="$(file_size "${_jar}")"
      remove_path "${_jar}"
      if [[ -f "${_ok}" ]]; then remove_path "${_ok}"; fi
      printf '%s\n' "${_name}" >> "${EVICTED}"
      removed_jars=$((removed_jars + 1))
      freed_bytes=$((freed_bytes + _sz))
    fi
  done
fi

# jar_gone <name>: the jar no longer exists (or was just evicted, which matters for --dry-run)
jar_gone() {
  [[ ! -f "${JARS}/$1" ]] || grep -Fxq -- "$1" "${EVICTED}"
}

# ---------------------------------------------------------------------------
# (4) orphan .ok markers
# ---------------------------------------------------------------------------
if [[ -d "${JARS}" ]]; then
  for _m in "${JARS}"/*.ok; do
    [[ -f "${_m}" && ! -L "${_m}" ]] || continue
    _mname="${_m##*/}"
    _jname="${_mname%.ok}"
    # a marker whose jar was evicted above is already gone (or reported) — only real orphans here
    if [[ ! -f "${JARS}/${_jname}" ]]; then
      remove_path "${_m}"
    fi
  done
fi

# ---------------------------------------------------------------------------
# (5) build contexts: unused for keep-days, or the jar inside is gone
# ---------------------------------------------------------------------------
if [[ -d "${CTXD}" ]]; then
  for _c in "${CTXD}"/*; do
    [[ -d "${_c}" && ! -L "${_c}" ]] || continue
    _rm=0
    _found=0
    for _j in "${_c}"/*.jar; do
      [[ -e "${_j}" ]] || continue
      _found=1
      if jar_gone "${_j##*/}"; then _rm=1; fi
    done
    if [[ "${_found}" -eq 0 ]]; then _rm=1; fi
    if [[ "${_rm}" -eq 0 ]] && older_than "${_c}" "${KEEP_MIN}"; then
      # a running workspace's context stays (relevant for --dry-run, where step 0 did not touch it)
      _inuse=0
      for _j in "${_c}"/*.jar; do
        [[ -e "${_j}" ]] && grep -Fxq -- "${_j##*/}" "${IN_USE}" && _inuse=1
      done
      [[ "${_inuse}" -eq 0 ]] && _rm=1
    fi
    if [[ "${_rm}" -eq 1 ]]; then
      remove_path "${_c}"
      removed_ctx=$((removed_ctx + 1))
    fi
  done
fi

# ---------------------------------------------------------------------------
# (6) pins of deleted workspaces (volume coder-<id>-home is gone)
# ---------------------------------------------------------------------------
if [[ -d "${PINS}" ]]; then
  if command -v docker >/dev/null 2>&1 && docker volume ls -q > "${WORK}/volumes.txt" 2>/dev/null; then
    for _p in "${PINS}"/*; do
      [[ -f "${_p}" && ! -L "${_p}" ]] || continue
      _id="${_p##*/}"
      if ! grep -Fxq -- "coder-${_id}-home" "${WORK}/volumes.txt"; then
        remove_path "${_p}"
        removed_pins=$((removed_pins + 1))
      fi
    done
  else
    echo "WARN: 'docker volume ls' is not available to this user: skipping the cleanup of pins of deleted workspaces" >&2
  fi
fi

# ---------------------------------------------------------------------------
# (7) Docker: build cache unused for keep-days, dangling images
# ---------------------------------------------------------------------------
# reclaimed <docker prune output> -> "1.2GB" (or "0B")
reclaimed() { sed -n 's/^Total reclaimed space: *//p' | tail -1 | tr -d '[:space:]'; }
if [[ "${DOCKER_PRUNE}" -eq 1 ]]; then
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    _until="$((KEEP_DAYS * 24))h"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "would run: docker builder prune -f --filter until=${_until}"
      echo "would run: docker image prune -f"
      docker system df 2>/dev/null || true
    else
      docker_build_cache="$(docker builder prune -f --filter "until=${_until}" 2>&1 | reclaimed)"
      docker_dangling_images="$(docker image prune -f 2>&1 | reclaimed)"
      echo "docker build cache (unused > ${_until}) reclaimed: ${docker_build_cache:-0B}"
      echo "docker dangling images reclaimed: ${docker_dangling_images:-0B}"
      docker_build_cache="${docker_build_cache:-0B}"
      docker_dangling_images="${docker_dangling_images:-0B}"
    fi
  else
    echo "WARN: docker is not available to this user: skipping the Docker prune" >&2
  fi
fi

DRY_FLAG=0
[[ "${DRY_RUN}" -eq 1 ]] && DRY_FLAG=1
echo "BBJ_CACHE_CLEANUP removed_jars=${removed_jars} freed_bytes=${freed_bytes} removed_ctx=${removed_ctx} removed_pins=${removed_pins} removed_tmp=${removed_tmp} kept_running=${kept_running} docker_build_cache=${docker_build_cache} docker_dangling_images=${docker_dangling_images} eviction_skipped=${eviction_skipped} dry_run=${DRY_FLAG}"
exit "${EXIT_CODE}"
