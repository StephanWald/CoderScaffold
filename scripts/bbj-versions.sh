#!/usr/bin/env bash
# scripts/bbj-versions.sh — Scrape the BBj builds index into <cache>/versions.json
#
# Usage: ./scripts/bbj-versions.sh [--cache-dir DIR] [--url URL] [-h|--help]
#
# Fetches the BBj cloud builds index page (plain HTML, ~280 KB) and writes
# <cache>/versions.json: every `cloudBBj<NNNN>` version plus the nightly `000`, each
# with the NEWEST jar per variant (BBj, BBjBaristaDemos, BBjBaristaAddonDemos) and its
# build timestamp, plus `rc` (highest 4-digit version) and `stable` (second highest).
# It downloads NO installer jar — it only reads the index page. The bbj-services
# workspace template reads versions.json at build time (live jar resolution); the
# jars themselves are fetched on demand by templates/bbj-services/bbj-fetch.sh.
#
# Legacy selects without the `cloud` prefix (BBj1221 ...) and BBjInfo*.properties
# entries are ignored. A jar is accepted only when its file name is exactly
# <Variant><ver>_<MM>-<DD>-<YYYY>_<HHMM>.jar with <ver> equal to its select's version.
#
# Options:
#   --cache-dir DIR  the cache root (wins over everything else)
#   --url URL        the builds index URL (wins over BBJ_BUILDS_URL; default
#                    https://bbjserver.basis.cloud/cloud-builds/builds-index.html)
#   -h, --help       show this help
#
# Cache dir resolution (mirrors compose.yaml): --cache-dir, then BBJ_CACHE_PATH, then
# ${CODER_DATA_DIR:-.}/bbj-cache. Relative paths resolve against the repo root. The
# directory is NOT created here: create it owned by uid 1000 (the coder container
# user), e.g. `sudo install -d -o 1000 -g 1000 -m 755 /srv/coder/bbj-cache`.
#
# The write is atomic (temp file in the cache root, then mv -f). On every failure the
# previous versions.json stays byte-identical.
#
# Exit codes:
#   0  — versions.json written
#   1  — usage/config error (bad option, cache dir missing or not writable, curl/awk missing)
#   2  — scrape failure (download failed, truncated, or the page has no nightly / fewer
#        than two cloud versions); the previous versions.json is untouched
#
# Stdout: one line per version, then BBJ_VERSIONS_WRITTEN=<path> versions=<n> rc=<ver> stable=<ver>
# Everything else goes to stderr. Runs on macOS bash 3.2 (BSD tools) and Ubuntu bash 5.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# BBJ_VERSIONS_NO_DOTENV=1: skip .env (set by templates/bbj-services/bbj-index-refresh.sh,
# which runs a copy of this script from a template directory that has no repo root).
ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -z "${BBJ_VERSIONS_NO_DOTENV:-}" && -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

cd "${PROJECT_ROOT}"

DEFAULT_URL="https://bbjserver.basis.cloud/cloud-builds/builds-index.html"
CACHE_DIR_OPT=""
URL_OPT=""

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cache-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --cache-dir needs a value" >&2; exit 1; }
      CACHE_DIR_OPT="$2"; shift 2 ;;
    --url)
      [[ $# -ge 2 ]] || { echo "ERROR: --url needs a value" >&2; exit 1; }
      URL_OPT="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "ERROR: unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

URL="${URL_OPT:-${BBJ_BUILDS_URL:-${DEFAULT_URL}}}"

# Cache dir: --cache-dir > BBJ_CACHE_PATH > ${CODER_DATA_DIR:-.}/bbj-cache.
# Relative values resolve against the repo root (compose resolves them against the
# compose.yaml directory, which is the repo root).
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
[[ -n "${CACHE_DIR}" ]] || { echo "ERROR: empty cache dir" >&2; exit 1; }

for _tool in curl awk; do
  command -v "${_tool}" >/dev/null 2>&1 || { echo "ERROR: ${_tool} not found on PATH" >&2; exit 1; }
done

if [[ ! -d "${CACHE_DIR}" ]]; then
  echo "ERROR: cache dir ${CACHE_DIR} does not exist. Create it owned by uid 1000 (the coder container user): sudo install -d -o 1000 -g 1000 -m 755 ${CACHE_DIR}" >&2
  exit 1
fi
if [[ ! -w "${CACHE_DIR}" ]]; then
  echo "ERROR: cache dir ${CACHE_DIR} is not writable by $(id -un). Run this as the owner (uid 1000) or root, or fix the ownership: sudo chown 1000:1000 ${CACHE_DIR}" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bbj-versions.XXXXXX")"
TMP_JSON="${CACHE_DIR}/.versions.json.$$"
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() {
  rm -rf "${WORK}"
  rm -f "${TMP_JSON}"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Download the page (exit 2 on any failure; the previous versions.json stays)
# ---------------------------------------------------------------------------
PAGE="${WORK}/page.html"
HDRS="${WORK}/headers.txt"
if ! curl -fsS --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 300 \
       -D "${HDRS}" -o "${PAGE}" "${URL}"; then
  echo "ERROR: could not download the builds index from ${URL}; keeping the previous versions.json" >&2
  exit 2
fi

# A truncated download was seen once (212992 of 277924 bytes): when the server
# announced a Content-Length, the body must match it.
CL="$(tr -d '\r' < "${HDRS}" | awk 'tolower($1) == "content-length:" { v = $2 } END { print v }')"
if [[ -n "${CL}" ]]; then
  GOT="$(wc -c < "${PAGE}" | tr -d '[:space:]')"
  if [[ "${CL}" != "${GOT}" ]]; then
    echo "ERROR: builds index truncated (Content-Length ${CL}, got ${GOT} bytes); keeping the previous versions.json" >&2
    exit 2
  fi
fi

# ---------------------------------------------------------------------------
# Parse: best (newest) jar per (version, variant).
# The HTML is loose (selects are not reliably closed), so a section is the text from
# one "<select" to the next. Only name="cloudBBj<digits>" sections count.
# Output rows: version TAB variant TAB sortkey(YYYYMMDDHHMM) TAB jar
# ---------------------------------------------------------------------------
ROWS="${WORK}/rows.tsv"
tr -d '\r' < "${PAGE}" | tr '\n\t' '  ' | LC_ALL=C awk '{ gsub(/<select/, "\n<select"); print }' | LC_ALL=C awk '
BEGIN {
  nvar = split("BBj BBjBaristaDemos BBjBaristaAddonDemos", VARS, " ")
}
/^<select/ {
  if (!match($0, /^<select[^>]*name="cloudBBj[0-9]+"/)) next
  tag = substr($0, RSTART, RLENGTH)
  if (!match(tag, /cloudBBj[0-9]+"/)) next
  ver = substr(tag, RSTART + 8, RLENGTH - 9)
  if (ver != "000" && ver !~ /^[0-9][0-9][0-9][0-9]$/) {
    print "WARN: skipping version " ver " (unsupported width)" > "/dev/stderr"
    next
  }
  rest = $0
  while (match(rest, /value="\/cloud\/[^"]*"/)) {
    val = substr(rest, RSTART + 14, RLENGTH - 15)
    rest = substr(rest, RSTART + RLENGTH)
    if (val ~ /\//) continue
    for (i = 1; i <= nvar; i++) {
      v = VARS[i]
      if (substr(val, 1, length(v)) != v) continue
      tail = substr(val, length(v) + 1)
      if (substr(tail, 1, length(ver) + 1) != ver "_") continue
      ts = substr(tail, length(ver) + 2)
      if (ts !~ /^[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9]\.jar$/) continue
      mm = substr(ts, 1, 2); dd = substr(ts, 4, 2); yy = substr(ts, 7, 4)
      hh = substr(ts, 12, 2); mi = substr(ts, 14, 2)
      key = yy mm dd hh mi
      k = ver "\t" v
      if (!(k in BEST) || key > BEST[k]) { BEST[k] = key; JAR[k] = val }
    }
  }
}
END {
  for (k in BEST) print k "\t" BEST[k] "\t" JAR[k]
}
' > "${ROWS}"

if [[ ! -s "${ROWS}" ]]; then
  echo "ERROR: no cloud builds found in the page from ${URL}; keeping the previous versions.json" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Build versions.json (schema 1). rc = highest 4-digit version, stable = second highest.
# Fewer than two 4-digit versions, or no 000 section, is a scrape failure.
# ---------------------------------------------------------------------------
GEN_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
STDOUT_LINES="${WORK}/stdout.txt"
LC_ALL=C sort "${ROWS}" | LC_ALL=C awk -F '\t' -v gen="${GEN_AT}" -v src="${URL}" -v outlines="${STDOUT_LINES}" -v jsonout="${TMP_JSON}" '
function jesc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
BEGIN { nv = split("BBj BBjBaristaDemos BBjBaristaAddonDemos", VARS, " ") }
{
  ver = $1; v = $2; key = $3; jar = $4
  if (jar !~ /^[A-Za-z0-9._-]+\.jar$/) { print "ERROR: unsafe jar name rejected: " jar > "/dev/stderr"; bad = 1; next }
  if (jar ~ /^\./) { bad = 1; next }
  if (!(ver in SEEN)) {
    SEEN[ver] = 1
    if (ver == "000") has000 = 1
    else { n4++; V4[n4] = ver }
  }
  JARS[ver SUBSEP v] = jar
  BUILT[ver SUBSEP v] = substr(key, 1, 4) "-" substr(key, 5, 2) "-" substr(key, 7, 2) " " substr(key, 9, 2) ":" substr(key, 11, 2)
}
END {
  if (bad) exit 3
  if (n4 < 2 || !has000) {
    print "ERROR: page structure unexpected (4-digit versions: " n4 ", nightly 000: " (has000 ? "yes" : "no") ")" > "/dev/stderr"
    exit 2
  }
  # descending numeric sort of the 4-digit versions (insertion sort; fixed width)
  for (i = 2; i <= n4; i++) {
    x = V4[i]; j = i - 1
    while (j >= 1 && V4[j] < x) { V4[j + 1] = V4[j]; j-- }
    V4[j + 1] = x
  }
  rc = V4[1]; stable = V4[2]
  order_n = 0
  for (i = 1; i <= n4; i++) ORDER[++order_n] = V4[i]
  ORDER[++order_n] = "000"

  printf "{\n  \"schema\": 1,\n  \"generated_at\": \"%s\",\n  \"source\": \"%s\",\n", gen, jesc(src) > jsonout
  printf "  \"rc\": \"%s\",\n  \"stable\": \"%s\",\n  \"nightly\": \"000\",\n  \"versions\": {\n", rc, stable > jsonout
  for (i = 1; i <= order_n; i++) {
    ver = ORDER[i]
    printf "    \"%s\": {\n", ver > jsonout
    cnt = 0
    for (j = 1; j <= nv; j++) if ((ver SUBSEP VARS[j]) in JARS) cnt++
    line = "VERSION " ver
    if (ver == rc) line = line " rc"
    if (ver == stable) line = line " stable"
    if (ver == "000") line = line " nightly"
    done = 0
    for (j = 1; j <= nv; j++) {
      v = VARS[j]
      if (!((ver SUBSEP v) in JARS)) continue
      done++
      printf "      \"%s\": { \"jar\": \"%s\", \"built\": \"%s\" }%s\n", v, jesc(JARS[ver SUBSEP v]), BUILT[ver SUBSEP v], (done < cnt ? "," : "") > jsonout
      line = line " " v "=" JARS[ver SUBSEP v]
    }
    printf "    }%s\n", (i < order_n ? "," : "") > jsonout
    print line > outlines
  }
  printf "  }\n}\n" > jsonout
  close(jsonout); close(outlines)
  print order_n "\t" rc "\t" stable
}
' > "${WORK}/summary.tsv" || {
  echo "ERROR: could not build versions.json from the page; keeping the previous versions.json" >&2
  exit 2
}

IFS=$'\t' read -r NVERS RC STABLE < "${WORK}/summary.tsv"
if [[ -z "${NVERS}" || -z "${RC}" || -z "${STABLE}" ]]; then
  echo "ERROR: could not build versions.json from the page; keeping the previous versions.json" >&2
  exit 2
fi

chmod 644 "${TMP_JSON}"
mv -f "${TMP_JSON}" "${CACHE_DIR}/versions.json"

cat "${STDOUT_LINES}"
echo "BBJ_VERSIONS_WRITTEN=${CACHE_DIR}/versions.json versions=${NVERS} rc=${RC} stable=${STABLE}"
exit 0
