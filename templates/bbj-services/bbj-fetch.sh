#!/bin/sh
# templates/bbj-services/bbj-fetch.sh — provisioner-side BBj installer fetch (POSIX sh)
#
# Runs inside the Coder server container (busybox ash + curl, uid 1000) as a Terraform
# local-exec step of the bbj-services template:
#   /bin/sh bbj-fetch.sh probe <jar>   resolve the signed URL, HEAD it, print the size (no download)
#   /bin/sh bbj-fetch.sh fetch         make sure the jar is in the cache, build the per-jar context
#   /bin/sh bbj-fetch.sh pin           record the jar of the image that was built for this workspace
#
# The download is a urlencoded POST (nightly_blds=cloud/<jar>) to the builds server's
# download CGI, which answers 302 with a signed CloudFront URL. The signed URL is a
# capability: it is NEVER printed (logs carry only its host). The vendor publishes no
# checksum (the S3 ETag is a multipart ETag), so integrity = TLS + byte count equal to the
# HEAD content-length + atomic rename + a completion marker written after the check.
#
# Cache layout under $BBJ_CACHE_DIR (shared with scripts/bbj-versions.sh and
# scripts/bbj-cache-cleanup.sh):
#   versions.json              written ONLY by scripts/bbj-versions.sh
#   jars/<jar>                 complete installer jar (immutable, timestamped name)
#   jars/<jar>.ok              one line: verified byte count; mtime = last use
#   jars/<jar>.lock/owner      mkdir lock; owner = "<pid> <epoch>"
#   tmp/                       partial downloads (<jar>.part.<pid>) and atomic-write staging
#   ctx/<stem>-<sha12>/        exactly: Dockerfile, playback.properties, certificate.bls, <jar>
#                              (hard link to jars/<jar>); directory mtime = last use
#   pins/<workspace-id>        one line: jar of the image last built successfully
#
# Environment:
#   BBJ_JAR                 jar file name (fetch, pin)
#   BBJ_JAR_SOURCE          live|pin|snapshot|none (logged only)
#   BBJ_VERSION, BBJ_VARIANT  used in error messages only
#   BBJ_CACHE_DIR           default /mnt/bbj-cache
#   BBJ_ASSETS_DIR          default /mnt/bbj-assets (certificate.bls, playback.properties)
#   BBJ_DOCKERFILE          absolute path of the template Dockerfile (fetch)
#   BBJ_CTX_DIR             build context dir; must lie directly under $BBJ_CACHE_DIR/ctx/
#   BBJ_WORKSPACE_ID        workspace id (pin)
#   BBJ_INDEX_STATUS, BBJ_INDEX_AGE  start-time versions.json refresh result (logged only,
#                           see bbj-index-refresh.sh)
#   BBJ_DOWNLOAD_CGI        default https://bbjserver.basis.cloud/cgi-bin/cloud-download.cgi
#   BBJ_LOCK_WAIT_SECONDS   default 5400
#   BBJ_LOCK_STALE_MINUTES  default 75
#
# Exit codes: 0 ok; 1 bad input or config (empty/invalid jar name, cache not writable,
# missing asset or Dockerfile, ctx outside the cache); 2 resolve/download failure (non-302,
# non-http(s) redirect, missing content-length, size mismatch); 3 lock wait timeout.
# Pin mode always exits 0 and only warns.
#
# Log lines:
#   BBJ_PROBE jar=<jar> host=<host> bytes=<n>
#   BBJ_FETCH jar=<jar> source=<src> cache=hit|downloaded bytes=<n> ctx=<dir> index=<status> index_age=<s>
#   BBJ_PIN workspace=<id> jar=<jar>
set -eu

: "${BBJ_CACHE_DIR:=/mnt/bbj-cache}"
: "${BBJ_ASSETS_DIR:=/mnt/bbj-assets}"
: "${BBJ_DOWNLOAD_CGI:=https://bbjserver.basis.cloud/cgi-bin/cloud-download.cgi}"
: "${BBJ_LOCK_WAIT_SECONDS:=5400}"
: "${BBJ_LOCK_STALE_MINUTES:=75}"
: "${BBJ_JAR:=}"
: "${BBJ_JAR_SOURCE:=unknown}"
: "${BBJ_VERSION:=}"
: "${BBJ_VARIANT:=}"
: "${BBJ_DOCKERFILE:=}"
: "${BBJ_CTX_DIR:=}"
: "${BBJ_WORKSPACE_ID:=}"
: "${BBJ_INDEX_STATUS:=unknown}"
: "${BBJ_INDEX_AGE:=}"

HELD_LOCK=""
PART_FILE=""

log() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() {
  _code="$1"; shift
  printf 'ERROR: %s\n' "$*" >&2
  exit "${_code}"
}

# Removes only what THIS process created: its lock and its partial download.
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() {
  if [ -n "${PART_FILE}" ]; then
    rm -f "${PART_FILE}"
  fi
  if [ -n "${HELD_LOCK}" ]; then
    rm -rf "${HELD_LOCK}"
    HELD_LOCK=""
  fi
}

# Jar names reach file paths and the CGI: letters, digits, dot, underscore, dash, .jar suffix,
# no leading dot.
valid_jar() {
  case "$1" in
    ""|.*|*[!A-Za-z0-9._-]*) return 1 ;;
    *.jar) return 0 ;;
    *) return 1 ;;
  esac
}

valid_id() {
  case "$1" in
    ""|*[!A-Za-z0-9-]*) return 1 ;;
    *) return 0 ;;
  esac
}

fsize() {
  stat -c %s "$1" 2>/dev/null || wc -c < "$1" | tr -d ' '
}

# POST the jar name to the download CGI; print the signed URL on stdout (captured by the
# caller, never echoed). Requires 302 and an http(s) target.
resolve_url() {
  _out=$(curl -sS --retry 3 --connect-timeout 20 --max-time 120 \
           -o /dev/null -w '%{http_code} %{redirect_url}' \
           --data-urlencode "nightly_blds=cloud/$1" "${BBJ_DOWNLOAD_CGI}") || {
    printf 'ERROR: could not reach the download CGI for %s\n' "$1" >&2
    return 2
  }
  _code="${_out%% *}"
  _url="${_out#* }"
  if [ "${_code}" != "302" ]; then
    printf 'ERROR: download CGI answered HTTP %s (expected 302) for %s\n' "${_code}" "$1" >&2
    return 2
  fi
  case "${_url}" in
    http://*|https://*) ;;
    *)
      printf 'ERROR: download CGI redirected to a non-http(s) target for %s\n' "$1" >&2
      return 2
      ;;
  esac
  printf '%s' "${_url}"
}

url_host() {
  _h="${1#*://}"
  printf '%s' "${_h%%/*}"
}

# HEAD the signed URL; print the content-length (digits, > 0).
content_length() {
  _hdr=$(curl -fsSI --connect-timeout 20 --max-time 60 "$1") || {
    printf 'ERROR: HEAD on the resolved download URL failed\n' >&2
    return 2
  }
  _cl=$(printf '%s\n' "${_hdr}" | tr -d '\r' | awk 'tolower($1) == "content-length:" { v = $2 } END { print v }')
  case "${_cl}" in
    ""|*[!0-9]*|0)
      printf 'ERROR: HEAD on the resolved download URL returned no usable content-length\n' >&2
      return 2
      ;;
  esac
  printf '%s' "${_cl}"
}

mode="${1:-}"

# ---------------------------------------------------------------------------
# probe <jar>
# ---------------------------------------------------------------------------
if [ "${mode}" = "probe" ]; then
  _pj="${2:-}"
  valid_jar "${_pj}" || die 1 "invalid jar name for probe: '${_pj}'"
  _purl=$(resolve_url "${_pj}") || exit 2
  _pbytes=$(content_length "${_purl}") || exit 2
  log "BBJ_PROBE jar=${_pj} host=$(url_host "${_purl}") bytes=${_pbytes}"
  exit 0
fi

# ---------------------------------------------------------------------------
# pin — never fails the apply
# ---------------------------------------------------------------------------
if [ "${mode}" = "pin" ]; then
  if ! valid_jar "${BBJ_JAR}"; then
    warn "pin skipped: invalid or empty BBJ_JAR '${BBJ_JAR}'"
    exit 0
  fi
  if ! valid_id "${BBJ_WORKSPACE_ID}"; then
    warn "pin skipped: invalid or empty BBJ_WORKSPACE_ID"
    exit 0
  fi
  if ! mkdir -p "${BBJ_CACHE_DIR}/pins" "${BBJ_CACHE_DIR}/tmp" 2>/dev/null; then
    warn "pin skipped: cannot create ${BBJ_CACHE_DIR}/pins (is the cache writable by uid 1000?)"
    exit 0
  fi
  _ptmp="${BBJ_CACHE_DIR}/tmp/pin.${BBJ_WORKSPACE_ID}.$$"
  if printf '%s\n' "${BBJ_JAR}" > "${_ptmp}" 2>/dev/null \
     && mv -f "${_ptmp}" "${BBJ_CACHE_DIR}/pins/${BBJ_WORKSPACE_ID}" 2>/dev/null; then
    log "BBJ_PIN workspace=${BBJ_WORKSPACE_ID} jar=${BBJ_JAR}"
  else
    rm -f "${_ptmp}"
    warn "pin skipped: could not write ${BBJ_CACHE_DIR}/pins/${BBJ_WORKSPACE_ID}"
  fi
  exit 0
fi

[ "${mode}" = "fetch" ] || die 1 "usage: bbj-fetch.sh probe <jar> | fetch | pin"

# ---------------------------------------------------------------------------
# fetch
# ---------------------------------------------------------------------------
if [ -z "${BBJ_JAR}" ]; then
  die 1 "no BBj jar resolved for version '${BBJ_VERSION}', variant '${BBJ_VARIANT}'. Run scripts/bbj-versions.sh on the host (it writes versions.json into the cache), check that this version offers that variant, then re-push the template (scripts/push-templates.sh)."
fi
valid_jar "${BBJ_JAR}" || die 1 "invalid BBj jar name '${BBJ_JAR}'"
[ -n "${BBJ_CACHE_DIR}" ] || die 1 "BBJ_CACHE_DIR is empty"

CTX_PREFIX="${BBJ_CACHE_DIR}/ctx/"
case "${BBJ_CTX_DIR}" in
  "${CTX_PREFIX}"?*) ;;
  *) die 1 "BBJ_CTX_DIR '${BBJ_CTX_DIR}' must lie under ${CTX_PREFIX}" ;;
esac
_ctxname="${BBJ_CTX_DIR#"${CTX_PREFIX}"}"
case "${_ctxname}" in
  */*|.*|*..*) die 1 "BBJ_CTX_DIR '${BBJ_CTX_DIR}' must be a single directory directly under ${CTX_PREFIX}" ;;
esac
[ -n "${BBJ_DOCKERFILE}" ] && [ -r "${BBJ_DOCKERFILE}" ] || die 1 "template Dockerfile not readable: '${BBJ_DOCKERFILE}'"
for _asset in certificate.bls playback.properties; do
  [ -r "${BBJ_ASSETS_DIR}/${_asset}" ] || die 1 "missing ${BBJ_ASSETS_DIR}/${_asset} (the asset folder holds certificate.bls and playback.properties)"
done

JARS="${BBJ_CACHE_DIR}/jars"
TMPD="${BBJ_CACHE_DIR}/tmp"
CTXROOT="${BBJ_CACHE_DIR}/ctx"
mkdir -p "${JARS}" "${TMPD}" "${CTXROOT}" 2>/dev/null \
  || die 1 "cannot create the cache directories under ${BBJ_CACHE_DIR}. Make it writable by uid 1000 (the coder container user): sudo install -d -o 1000 -g 1000 -m 755 <host cache dir>"
[ -w "${JARS}" ] && [ -w "${TMPD}" ] && [ -w "${CTXROOT}" ] \
  || die 1 "${BBJ_CACHE_DIR} is not writable by uid $(id -u). Fix the ownership on the host: sudo chown -R 1000:1000 <host cache dir>"

JAR_PATH="${JARS}/${BBJ_JAR}"
OK_PATH="${JARS}/${BBJ_JAR}.ok"
LOCK="${JARS}/${BBJ_JAR}.lock"

trap cleanup EXIT
trap 'exit 143' INT TERM

is_hit() {
  [ -f "${JAR_PATH}" ] && [ -f "${OK_PATH}" ] || return 1
  _mark=$(cat "${OK_PATH}" 2>/dev/null || true)
  [ -n "${_mark}" ] && [ "${_mark}" = "$(fsize "${JAR_PATH}")" ]
}

lock_is_stale() {
  _owner=$(cat "${LOCK}/owner" 2>/dev/null || true)
  _opid="${_owner%% *}"
  case "${_opid}" in
    ""|*[!0-9]*) ;;
    *) if ! kill -0 "${_opid}" 2>/dev/null; then return 0; fi ;;
  esac
  if [ -n "$(find "${LOCK}" -maxdepth 0 -mmin "+${BBJ_LOCK_STALE_MINUTES}" 2>/dev/null)" ]; then
    return 0
  fi
  return 1
}

# Returns 0 when this process now holds the lock, 1 when another start finished the jar
# meanwhile (no lock held, nothing to download). Exits 3 on a wait timeout.
acquire_lock() {
  _waited=0
  while :; do
    if mkdir "${LOCK}" 2>/dev/null; then
      HELD_LOCK="${LOCK}"
      printf '%s %s\n' "$$" "$(date +%s)" > "${LOCK}/owner"
      return 0
    fi
    if [ ! -d "${LOCK}" ]; then
      die 1 "cannot create the lock ${LOCK} (cache not writable?)"
    fi
    if is_hit; then
      return 1
    fi
    if lock_is_stale; then
      warn "removing stale lock ${LOCK}"
      rm -rf "${LOCK}"
      continue
    fi
    if [ "${_waited}" -ge "${BBJ_LOCK_WAIT_SECONDS}" ]; then
      die 3 "gave up waiting ${BBJ_LOCK_WAIT_SECONDS}s for another download of ${BBJ_JAR}"
    fi
    sleep 5
    _waited=$((_waited + 5))
    if [ $((_waited % 60)) -eq 0 ]; then
      log "waiting for another download of ${BBJ_JAR} (${_waited}s)"
    fi
  done
}

CACHE_STATE="hit"
if ! is_hit; then
  if acquire_lock; then
    # Re-check under the lock: another start may have finished while we waited for the mkdir.
    if ! is_hit; then
      CACHE_STATE="downloaded"
      _url=$(resolve_url "${BBJ_JAR}") || exit 2
      _want=$(content_length "${_url}") || exit 2
      log "downloading ${BBJ_JAR} (${_want} bytes) from $(url_host "${_url}")"
      PART_FILE="${TMPD}/${BBJ_JAR}.part.$$"
      curl -fsS --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 3600 \
           -o "${PART_FILE}" "${_url}" \
        || die 2 "download of ${BBJ_JAR} failed"
      _got=$(fsize "${PART_FILE}")
      if [ "${_got}" != "${_want}" ]; then
        die 2 "size mismatch for ${BBJ_JAR}: got ${_got} bytes, expected ${_want}"
      fi
      mv -f "${PART_FILE}" "${JAR_PATH}"
      PART_FILE=""
      printf '%s\n' "${_got}" > "${TMPD}/${BBJ_JAR}.ok.$$"
      mv -f "${TMPD}/${BBJ_JAR}.ok.$$" "${OK_PATH}"
    fi
    rm -rf "${LOCK}"
    HELD_LOCK=""
  fi
fi

# Last use: the cleanup job keys its retention on this mtime.
touch "${OK_PATH}"
BYTES=$(fsize "${JAR_PATH}")

# Build context: exactly Dockerfile, playback.properties, certificate.bls and the jar.
mkdir -p "${BBJ_CTX_DIR}" || die 1 "cannot create ${BBJ_CTX_DIR}"
stage_copy() {
  # $1 source, $2 file name in the context
  if cp "$1" "${TMPD}/ctx.$2.$$" && mv -f "${TMPD}/ctx.$2.$$" "${BBJ_CTX_DIR}/$2"; then
    return 0
  fi
  rm -f "${TMPD}/ctx.$2.$$"
  die 1 "could not copy $1 into the build context"
}
stage_copy "${BBJ_DOCKERFILE}" Dockerfile
stage_copy "${BBJ_ASSETS_DIR}/playback.properties" playback.properties
stage_copy "${BBJ_ASSETS_DIR}/certificate.bls" certificate.bls

if ! [ "${JAR_PATH}" -ef "${BBJ_CTX_DIR}/${BBJ_JAR}" ]; then
  _link="${TMPD}/ctx.${BBJ_JAR}.$$"
  rm -f "${_link}"
  if ! ln "${JAR_PATH}" "${_link}" 2>/dev/null; then
    warn "hard link failed (different filesystem?); copying the jar into the build context"
    cp "${JAR_PATH}" "${_link}" || { rm -f "${_link}"; die 1 "could not place ${BBJ_JAR} in the build context"; }
  fi
  mv -f "${_link}" "${BBJ_CTX_DIR}/${BBJ_JAR}"
fi

# Remove anything else so the context holds exactly the four files.
for _e in "${BBJ_CTX_DIR}"/* "${BBJ_CTX_DIR}"/.[!.]* "${BBJ_CTX_DIR}"/..?*; do
  [ -e "${_e}" ] || [ -L "${_e}" ] || continue
  case "${_e##*/}" in
    Dockerfile|playback.properties|certificate.bls|"${BBJ_JAR}") ;;
    *) rm -rf -- "${_e}" ;;
  esac
done
touch "${BBJ_CTX_DIR}"

log "BBJ_FETCH jar=${BBJ_JAR} source=${BBJ_JAR_SOURCE} cache=${CACHE_STATE} bytes=${BYTES} ctx=${BBJ_CTX_DIR} index=${BBJ_INDEX_STATUS} index_age=${BBJ_INDEX_AGE}"
exit 0
