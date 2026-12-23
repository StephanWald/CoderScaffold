#!/bin/sh
# templates/bbj-services/bbj-index-refresh.sh — refresh versions.json at workspace start (POSIX sh)
#
# Called at PLAN time on the provisioner (the Coder server container) by the template's
# data "external" "bbj_index", only on a workspace START. The jar is chosen from
# versions.json during the plan, so a refresh in bbj-fetch.sh (apply time) would be too late.
#
#   /bin/sh bbj-index-refresh.sh <cache-dir> <max-age-seconds> <timeout-seconds>
#
# When <cache-dir>/versions.json is older than <max-age-seconds>, it runs the staged copy of
# scripts/bbj-versions.sh (bbj-versions.sh next to this file, copied in by
# scripts/push-templates.sh) under `timeout`. The builds server needs about 20 s to render
# the page. Concurrent starts share one refresh through a mkdir lock; the others wait for it.
#
# Best effort by contract: it ALWAYS exits 0 and prints exactly one JSON object, because a
# failing external data source would fail the workspace build. On any failure the previous
# versions.json stays (bbj-versions.sh writes atomically) and the start uses it.
#
# Output: {"path": "<cache>/versions.json", "status": "<s>", "age": "<seconds before>"}
#   age: seconds, or "missing" when there was no versions.json
#   status: fresh | refreshed | refreshed-by-other | failed | timeout | no-scraper | no-cache
# The template's terraform_data.bbj_fetch passes status and age to bbj-fetch.sh, which logs
# them on its BBJ_FETCH line (index=<status> index_age=<age>).

cat >/dev/null 2>&1 || true   # consume the provider's JSON query on stdin

CACHE="${1:-/mnt/bbj-cache}"
MAX_AGE="${2:-300}"
LIMIT="${3:-45}"
HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
FILE="${CACHE%/}/versions.json"
LOCK="${CACHE%/}/tmp/versions-refresh.lock"

out() {
  printf '{"path": "%s", "status": "%s", "age": "%s"}\n' "${FILE}" "$1" "${AGE:-}"
  exit 0
}

case "${MAX_AGE}" in ""|*[!0-9]*) MAX_AGE=300 ;; esac
case "${LIMIT}" in ""|*[!0-9]*) LIMIT=45 ;; esac

now=$(date +%s)
mtime() { stat -c %Y "$1" 2>/dev/null || echo 0; }

[ -d "${CACHE}" ] && [ -w "${CACHE}" ] || { AGE=""; out no-cache; }

if [ -f "${FILE}" ]; then
  AGE=$(( now - $(mtime "${FILE}") ))
  [ "${AGE}" -lt "${MAX_AGE}" ] && out fresh
else
  AGE=missing
fi

[ -f "${HERE}/bbj-versions.sh" ] || out no-scraper

mkdir -p "${CACHE%/}/tmp" 2>/dev/null || true
# A lock left behind by a killed run is stale after LIMIT + 30 seconds.
if [ -d "${LOCK}" ] && [ $(( now - $(mtime "${LOCK}") )) -gt $(( LIMIT + 30 )) ]; then
  rmdir "${LOCK}" 2>/dev/null || true
fi

if mkdir "${LOCK}" 2>/dev/null; then
  BBJ_VERSIONS_NO_DOTENV=1 timeout "${LIMIT}" bash "${HERE}/bbj-versions.sh" --cache-dir "${CACHE}" >/dev/null 2>&1
  rc=$?
  rmdir "${LOCK}" 2>/dev/null || true
  case "${rc}" in
    0) out refreshed ;;
    124|143) out timeout ;;
    *) out failed ;;
  esac
fi

# Another start is refreshing right now: wait for it (bounded), then use its result.
waited=0
while [ -d "${LOCK}" ] && [ "${waited}" -lt "${LIMIT}" ]; do
  sleep 1
  waited=$(( waited + 1 ))
done
[ $(( $(date +%s) - $(mtime "${FILE}") )) -lt "${MAX_AGE}" ] && out refreshed-by-other
out failed
