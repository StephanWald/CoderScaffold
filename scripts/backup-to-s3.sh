#!/usr/bin/env bash
# scripts/backup-to-s3.sh — Opt-in, off-site, write-only, encrypted backup to S3
#
# Usage: scripts/backup-to-s3.sh [--dry-run] [--help]
#
# Each run uploads ONE folder:  s3://BUCKET/HOST_ID/RUN_ID/   (RUN_ID = UTC %Y-%m-%dT%H%M%SZ)
#   db.dump.age                    the scripts/backup.sh Postgres dump, age-encrypted
#   ws-OWNER-WORKSPACE.tar.gz.age  one per home volume that holds the ~/.coder-backup marker
#   manifest.json                  uploaded LAST: items, bytes, sha256, failures (completeness marker)
# Home volumes without the marker, the shared per-owner -claude volume and every
# other volume are never read beyond the marker check. Workspace tarballs skip
# caches/build output (node_modules, .m2/repository, target, ...) plus the
# patterns in the volume's own ~/.backupignore (GNU tar exclude patterns).
#
# Encryption: every payload is age-encrypted to the PUBLIC recipient(s) in
# BACKUP_AGE_RECIPIENT. This host can encrypt but never decrypt; keep the private
# key off-host (see README). Upload uses only object-creation calls (put-object,
# or multipart `aws s3 cp` above BACKUP_SINGLE_PUT_MAX_BYTES). The script never
# lists, reads, heads or deletes S3 objects, so the credential needs only
# s3:PutObject + s3:AbortMultipartUpload on BUCKET/HOST_ID/*.
#
# Configuration (read from .env, same set -a pattern as backup.sh):
#   Required:  BACKUP_S3_BUCKET, BACKUP_S3_REGION, BACKUP_HOST_ID, BACKUP_AGE_RECIPIENT
#              (one or more space-separated age1... PUBLIC keys), and
#              BACKUP_AWS_ACCESS_KEY_ID + BACKUP_AWS_SECRET_ACCESS_KEY unless
#              BACKUP_AWS_USE_INSTANCE_ROLE=true
#   Optional:  CODER_DATA_DIR                host data location (default: the repo root). Sets the
#                                            backups dir <CODER_DATA_DIR>/backups, the staging default
#                                            and the lock location. Inherited by backup.sh, so the DB
#                                            dump and BACKUP_KEEP_LOCAL_DUMP follow it too.
#              BACKUP_S3_ENDPOINT_URL        S3-compatible endpoint (tests, MinIO)
#              BACKUP_DOCKER_NETWORK         attach the aws-cli container to this network
#              BACKUP_INCLUDE_DB             default true
#              BACKUP_KEEP_LOCAL_DUMP        default false: delete the plaintext dump this run
#                                            created once its encrypted copy is uploaded
#              BACKUP_VOLUME_NAME_REGEX      default ^coder-<uuid>-home$ (applied to volume
#                                            names BEFORE any inspect or helper run)
#              BACKUP_SINGLE_PUT_MAX_BYTES   default 5368709120 (5 GiB; larger files go multipart)
#              BACKUP_STAGING_DIR            default ${CODER_DATA_DIR}/backups/s3-staging
#                                            (CODER_DATA_DIR defaults to the repo root)
#              BACKUP_AWS_CLI_IMAGE          default amazon/aws-cli:2.44.5
#
# Exit codes:
#   0  everything uploaded
#   1  at least one item failed, but the others and the manifest were uploaded
#      (the manifest lists the failures)
#   2  configuration or usage error, nothing attempted
#   3  run-level failure (Docker or tools unavailable, lock held, manifest upload failed)
#
# --dry-run encrypts into the staging dir (kept, path printed) and uploads nothing.
#
# Final stdout lines:
#   BACKUP_S3_RUN=s3://BUCKET/HOST_ID/RUN_ID/
#   BACKUP_S3_STATUS=ok|partial|failed|dry-run
#
# Security notes: AWS keys are exported only into a subshell and handed to the
# aws-cli container as `-e NAME` (never on argv); host ~/.aws is never used.
# Bash 3.2 compatible; the only host tool needed beyond coreutils is docker.
set -uo pipefail

SCRIPT_VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"
}

log() { echo "backup-to-s3: $*"; }
logerr() { echo "backup-to-s3: $*" >&2; }
die_cfg() { logerr "ERROR (config): $*"; exit 2; }

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    -h | --help) usage; exit 0 ;;
    *) logerr "ERROR: unknown argument: ${arg}"; usage >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# .env — same canonical pattern as backup.sh
# ---------------------------------------------------------------------------
ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
else
  logerr "WARN: .env not found at ${ENV_FILE}"
fi

# ---------------------------------------------------------------------------
# Configuration + validation (exit 2 BEFORE any docker call)
# ---------------------------------------------------------------------------
BUCKET="${BACKUP_S3_BUCKET:-}"
REGION="${BACKUP_S3_REGION:-}"
HOST_ID="${BACKUP_HOST_ID:-}"
AGE_RECIPIENT="${BACKUP_AGE_RECIPIENT:-}"
USE_ROLE="${BACKUP_AWS_USE_INSTANCE_ROLE:-false}"
ENDPOINT_URL="${BACKUP_S3_ENDPOINT_URL:-}"
DOCKER_NETWORK="${BACKUP_DOCKER_NETWORK:-}"
INCLUDE_DB="${BACKUP_INCLUDE_DB:-true}"
KEEP_LOCAL_DUMP="${BACKUP_KEEP_LOCAL_DUMP:-false}"
# Default kept in a variable: a "}" inside ${VAR:-...} would end the expansion early.
DEFAULT_VOLUME_RE='^coder-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-home$'
VOLUME_RE="${BACKUP_VOLUME_NAME_REGEX:-${DEFAULT_VOLUME_RE}}"
SINGLE_PUT_MAX="${BACKUP_SINGLE_PUT_MAX_BYTES:-5368709120}"

# CODER_DATA_DIR resolution (keep identical in backup.sh, backup-to-s3.sh, check-host.sh)
#   unset, empty, "." or "./" -> the repo root (today's behaviour, paths unchanged)
#   absolute path             -> that path (one trailing "/" removed; "/" stays "/")
#   relative path             -> repo root + path (matches how compose resolves bind sources)
_dd="${CODER_DATA_DIR:-}"
case "${_dd}" in
  ""|"."|"./") DATA_DIR="${PROJECT_ROOT}" ;;
  "/")         DATA_DIR="/" ;;
  /*)          DATA_DIR="${_dd%/}" ;;
  *)           _dd="${_dd#./}"; DATA_DIR="${PROJECT_ROOT}/${_dd%/}" ;;
esac
BACKUP_DIR="${DATA_DIR%/}/backups"

STAGING_BASE="${BACKUP_STAGING_DIR:-${BACKUP_DIR}/s3-staging}"
AWS_CLI_IMAGE="${BACKUP_AWS_CLI_IMAGE:-amazon/aws-cli:2.44.5}"

[[ "${BUCKET}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die_cfg "BACKUP_S3_BUCKET missing or not a valid bucket name"
[[ "${REGION}" =~ ^[a-z0-9-]+$ ]] || die_cfg "BACKUP_S3_REGION missing or invalid"
[[ "${HOST_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || die_cfg "BACKUP_HOST_ID missing or invalid (allowed: A-Za-z0-9._-, max 63 chars)"
[[ "${AGE_RECIPIENT}" == *AGE-SECRET-KEY* ]] && die_cfg "BACKUP_AGE_RECIPIENT contains a PRIVATE key; put only the public age1... key on this host"
RECIPIENTS=()
for r in ${AGE_RECIPIENT}; do
  [[ "${r}" =~ ^age1[0-9a-z]+$ ]] || die_cfg "BACKUP_AGE_RECIPIENT entry is not an age1... public key"
  RECIPIENTS[${#RECIPIENTS[@]}]="${r}"
done
[[ ${#RECIPIENTS[@]} -ge 1 ]] || die_cfg "BACKUP_AGE_RECIPIENT is empty (age1... public key required)"
[[ "${USE_ROLE}" == true || "${USE_ROLE}" == false ]] || die_cfg "BACKUP_AWS_USE_INSTANCE_ROLE must be true or false"
[[ "${INCLUDE_DB}" == true || "${INCLUDE_DB}" == false ]] || die_cfg "BACKUP_INCLUDE_DB must be true or false"
[[ "${KEEP_LOCAL_DUMP}" == true || "${KEEP_LOCAL_DUMP}" == false ]] || die_cfg "BACKUP_KEEP_LOCAL_DUMP must be true or false"
if [[ "${USE_ROLE}" != true ]]; then
  [[ -n "${BACKUP_AWS_ACCESS_KEY_ID:-}" ]] || die_cfg "BACKUP_AWS_ACCESS_KEY_ID missing (or set BACKUP_AWS_USE_INSTANCE_ROLE=true)"
  [[ -n "${BACKUP_AWS_SECRET_ACCESS_KEY:-}" ]] || die_cfg "BACKUP_AWS_SECRET_ACCESS_KEY missing (or set BACKUP_AWS_USE_INSTANCE_ROLE=true)"
fi
[[ -z "${ENDPOINT_URL}" || "${ENDPOINT_URL}" =~ ^https?://[^[:space:]]+$ ]] || die_cfg "BACKUP_S3_ENDPOINT_URL must be an http(s) URL"
[[ -z "${DOCKER_NETWORK}" || "${DOCKER_NETWORK}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die_cfg "BACKUP_DOCKER_NETWORK is not a valid network name"
[[ "${SINGLE_PUT_MAX}" =~ ^[0-9]+$ ]] || die_cfg "BACKUP_SINGLE_PUT_MAX_BYTES must be a number"
[[ "${SINGLE_PUT_MAX}" -le 5368709120 ]] || die_cfg "BACKUP_SINGLE_PUT_MAX_BYTES must be <= 5368709120 (5 GiB, the put-object limit)"
[[ "${AWS_CLI_IMAGE}" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || die_cfg "BACKUP_AWS_CLI_IMAGE is not a valid image reference"
# A regex that fails to compile returns status 2 from [[ =~ ]].
_rc=0
# shellcheck disable=SC2319  # the status of this [[ =~ ]] test is intended: 2 means the regex failed to compile
[[ "x" =~ ${VOLUME_RE} ]] || _rc=$?
[[ "${_rc}" -le 1 ]] || die_cfg "BACKUP_VOLUME_NAME_REGEX is not a valid extended regex"
case "${STAGING_BASE}" in
  /*) ;;
  *) STAGING_BASE="${PROJECT_ROOT}/${STAGING_BASE}" ;;
esac
case "${STAGING_BASE}${BACKUP_DIR}${PROJECT_ROOT}" in
  *:* | *$'\n'*) die_cfg "staging dir / backups dir / project path must not contain ':' or newlines (docker -v syntax)" ;;
esac

RUN_ID="$(date -u +%Y-%m-%dT%H%M%SZ)"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
KEY_PREFIX="${HOST_ID}/${RUN_ID}/"
RUN_URI="s3://${BUCKET}/${KEY_PREFIX}"
HOST_UID_VAL="$(id -u)"
HOST_GID_VAL="$(id -g)"
TOOLS_IMAGE="coder-backup-tools:a1u-alpine3.25.1"
STAGE="${STAGING_BASE}/${RUN_ID}"

# Ephemeral set skipped in every workspace tarball (GNU tar --exclude-from patterns)
DEFAULT_EXCLUDES=(node_modules .npm .m2/repository .gradle/caches target build dist .venv __pycache__ .pub-cache .dart_tool .cache pgdata .pgdata postgres-data mysql-data)

# ---------------------------------------------------------------------------
# State (indexed arrays + counters only: bash 3.2 safe under set -u)
# ---------------------------------------------------------------------------
N_ITEMS=0
N_FAIL=0
SKIPPED_UNMARKED=0
USED_NAMES=""
LOCK_DIR="${BACKUP_DIR}/.backup-to-s3.lock"
LOCK_HELD=false
STAGE_CREATED=false
DB_DUMP_PATH=""
DB_ITEM_INDEX=-1

# JSON string escaper (strips control characters, escapes \ and ")
jesc() {
  printf '%s' "${1:-}" | tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
# short single-line message, no control chars, bounded length
shorten() {
  printf '%s' "${1:-}" | tr '\n\r\t' '   ' | tr -d '\000-\037' | cut -c1-300
}
sanitize() {
  local s
  s="$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-64)"
  [[ -n "${s}" ]] || s="unknown"
  printf '%s' "${s}"
}

record_failure() { # item stage message
  FAIL_ITEM[N_FAIL]="$1"
  FAIL_STAGE[N_FAIL]="$2"
  FAIL_MSG[N_FAIL]="$(shorten "$3")"
  N_FAIL=$((N_FAIL + 1))
  logerr "FAILURE item=$1 stage=$2: $(shorten "$3")"
}

add_item() { # file kind owner workspace workspace_id volume sha bytes status warning
  ITEM_FILE[N_ITEMS]="$1"
  ITEM_KIND[N_ITEMS]="$2"
  ITEM_OWNER[N_ITEMS]="$3"
  ITEM_WS[N_ITEMS]="$4"
  ITEM_WSID[N_ITEMS]="$5"
  ITEM_VOL[N_ITEMS]="$6"
  ITEM_SHA[N_ITEMS]="$7"
  ITEM_BYTES[N_ITEMS]="$8"
  ITEM_STATUS[N_ITEMS]="$9"
  ITEM_WARN[N_ITEMS]="${10}"
  ITEM_INCLUDE[N_ITEMS]=1
  N_ITEMS=$((N_ITEMS + 1))
}

# shellcheck disable=SC2329  # invoked via trap
cleanup() {
  local rc=$?
  if [[ "${STAGE_CREATED}" == true && "${DRY_RUN}" != true && -d "${STAGE}" ]]; then
    if ! rm -rf "${STAGE}" 2>/dev/null; then
      # files written by a root container may not be removable by the host user
      docker run --rm --network none -v "${STAGING_BASE}:/p" "${TOOLS_IMAGE}" rm -rf "/p/${RUN_ID}" >/dev/null 2>&1 || true
      rm -rf "${STAGE}" 2>/dev/null || true
    fi
  fi
  if [[ "${LOCK_HELD}" == true ]]; then
    rm -rf "${LOCK_DIR}" 2>/dev/null || true
  fi
  exit "${rc}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Docker + lock (exit 3 on failure)
# ---------------------------------------------------------------------------
cd "${PROJECT_ROOT}" || exit 3
if ! docker info >/dev/null 2>&1; then
  logerr "ERROR: docker is not available"
  exit 3
fi

mkdir -p "${BACKUP_DIR}" || exit 3
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  old_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
  if [[ -n "${old_pid}" ]] && kill -0 "${old_pid}" 2>/dev/null; then
    logerr "ERROR: another backup-to-s3 run holds the lock (pid ${old_pid})"
    exit 3
  fi
  logerr "WARN: removing stale lock (pid '${old_pid}' is gone)"
  rm -rf "${LOCK_DIR}"
  if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
    logerr "ERROR: could not take the lock ${LOCK_DIR}"
    exit 3
  fi
fi
LOCK_HELD=true
echo "$$" > "${LOCK_DIR}/pid"

# ---------------------------------------------------------------------------
# Tools image (age + GNU tar), built once from a stdin Dockerfile
# ---------------------------------------------------------------------------
if ! docker image inspect "${TOOLS_IMAGE}" >/dev/null 2>&1; then
  log "building tools image ${TOOLS_IMAGE}"
  if ! printf 'FROM alpine:3.25.1\nRUN apk add --no-cache age tar\n' | docker build -q -t "${TOOLS_IMAGE}" - >/dev/null; then
    logerr "ERROR: could not build the tools image"
    exit 3
  fi
fi

# Staging dir (mode 700). Removed by the EXIT trap except in --dry-run.
( umask 077; mkdir -p "${STAGE}" ) || { logerr "ERROR: cannot create staging dir ${STAGE}"; exit 3; }
chmod 700 "${STAGING_BASE}" "${STAGE}" 2>/dev/null || true
STAGE_CREATED=true
printf '%s\n' "${DEFAULT_EXCLUDES[@]}" > "${STAGE}/excludes.txt"

# ---------------------------------------------------------------------------
# Helpers that run in containers
# ---------------------------------------------------------------------------
# Encrypt one plaintext file: $1 = file name under /in ; recipients follow.
# shellcheck disable=SC2016  # the script is for the container shell, not this one
ENC_SCRIPT='
f=$1; out=$2; shift 2
rargs=""
for r in "$@"; do rargs="$rargs -r $r"; done
age $rargs -o "/out/$out" "/in/$f" || exit 12
chown "$HOST_UID:$HOST_GID" "/out/$out" 2>/dev/null
chmod 600 "/out/$out"
'

# Tar a volume ($1 = output name), pipe into age. Exit: 0 ok, 10 ok with
# warnings (files changed while reading), 11 tar failed, 12 age failed.
# shellcheck disable=SC2016
TAR_SCRIPT='
out=$1; shift
rargs=""
for r in "$@"; do rargs="$rargs -r $r"; done
ex="--exclude-from=/excl/excludes.txt"
if [ -f /src/.backupignore ] && [ ! -L /src/.backupignore ]; then
  ex="$ex --exclude-from=/src/.backupignore"
fi
rm -f /tmp/tar.rc
( tar --numeric-owner --sparse --warning=no-file-changed --warning=no-file-removed \
      $ex -C /src -czf - . ; echo $? > /tmp/tar.rc ) | age $rargs -o "/out/$out"
age_rc=$?
tar_rc=$(cat /tmp/tar.rc 2>/dev/null || echo 99)
if [ "$age_rc" -ne 0 ]; then rm -f "/out/$out"; exit 12; fi
if [ "$tar_rc" -gt 1 ]; then rm -f "/out/$out"; exit 11; fi
chown "$HOST_UID:$HOST_GID" "/out/$out" 2>/dev/null
chmod 600 "/out/$out"
if [ "$tar_rc" -eq 1 ]; then exit 10; fi
exit 0
'

# sha256 + byte size of one staged file (computed inside the tools container)
H_SHA=""
H_BYTES=""
hash_staged() { # file name in $STAGE
  local out
  out="$(docker run --rm --network none -v "${STAGE}:/out:ro" "${TOOLS_IMAGE}" sh -c \
    'f="/out/$1"; printf "%s %s\n" "$(sha256sum < "$f" | cut -d" " -f1)" "$(wc -c < "$f" | tr -d " ")"' sh "$1" 2>/dev/null)" || return 1
  H_SHA="${out%% *}"
  H_BYTES="${out##* }"
  [[ "${H_SHA}" =~ ^[0-9a-f]{64}$ && "${H_BYTES}" =~ ^[0-9]+$ ]]
}

# ---------------------------------------------------------------------------
# Step d: database dump
# ---------------------------------------------------------------------------
do_db() {
  local out rc=0 dump err
  log "DB: running scripts/backup.sh"
  out="$("${SCRIPT_DIR}/backup.sh" 2>&1)" || rc=$?
  printf '%s\n' "${out}" | sed 's/^/  backup.sh: /' >&2
  dump="$(printf '%s\n' "${out}" | sed -n 's/^BACKUP_FILE=//p' | tail -1)"
  if [[ "${rc}" -ne 0 || -z "${dump}" || ! -f "${dump}" ]]; then
    record_failure db dump "backup.sh failed (exit ${rc}) or printed no BACKUP_FILE="
    return 0
  fi
  case "${dump}" in *:*) record_failure db dump "dump path contains ':'"; return 0 ;; esac
  DB_DUMP_PATH="${dump}"
  if ! err="$(docker run --rm --network none -e "HOST_UID=${HOST_UID_VAL}" -e "HOST_GID=${HOST_GID_VAL}" \
        -v "$(dirname "${dump}"):/in:ro" -v "${STAGE}:/out" "${TOOLS_IMAGE}" \
        sh -c "${ENC_SCRIPT}" sh "$(basename "${dump}")" db.dump.age "${RECIPIENTS[@]}" 2>&1)"; then
    record_failure db encrypt "${err}"
    rm -f "${STAGE}/db.dump.age"
    return 0
  fi
  if ! hash_staged db.dump.age; then
    record_failure db hash "could not hash db.dump.age"
    return 0
  fi
  add_item db.dump.age db "" "" "" "" "${H_SHA}" "${H_BYTES}" ok ""
  DB_ITEM_INDEX=$((N_ITEMS - 1))
  log "DB: encrypted ${H_BYTES} bytes"
}

# ---------------------------------------------------------------------------
# Step e: marked home volumes
# ---------------------------------------------------------------------------
do_workspaces() {
  local vols vol rc labels owner wsname wsid name err status warn
  if ! vols="$(docker volume ls -q --filter label=coder.workspace_id 2>/dev/null)"; then
    record_failure workspaces list "docker volume ls failed"
    return 0
  fi
  while IFS= read -r vol; do
    [[ -n "${vol}" ]] || continue
    # Name filter BEFORE any inspect or helper run
    [[ "${vol}" =~ ${VOLUME_RE} ]] || continue

    # Marker check: read-only helper, regular file, not a symlink
    rc=0
    docker run --rm --network none -v "${vol}:/src:ro" "${TOOLS_IMAGE}" \
      sh -c '[ -f /src/.coder-backup ] && [ ! -L /src/.coder-backup ]' >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" -eq 1 ]]; then
      SKIPPED_UNMARKED=$((SKIPPED_UNMARKED + 1))
      continue
    elif [[ "${rc}" -ne 0 ]]; then
      record_failure "${vol}" marker-check "marker check failed (docker exit ${rc})"
      continue
    fi

    if ! labels="$(docker volume inspect -f '{{index .Labels "coder.owner"}}|{{index .Labels "coder.workspace_name_at_creation"}}|{{index .Labels "coder.workspace_id"}}' "${vol}" 2>/dev/null)"; then
      record_failure "${vol}" inspect "docker volume inspect failed"
      continue
    fi
    owner="${labels%%|*}"
    wsname="${labels#*|}"; wsname="${wsname%%|*}"
    wsid="${labels##*|}"
    [[ "${wsid}" =~ ^[0-9a-fA-F-]{36}$ ]] || wsid="unknown"
    owner="$(sanitize "${owner}")"
    wsname="$(sanitize "${wsname}")"
    name="ws-${owner}-${wsname}.tar.gz.age"
    if grep -Fxq -- "${name}" <<< "${USED_NAMES}"; then
      name="ws-${owner}-${wsname}-$(printf '%s' "${wsid}" | cut -c1-8).tar.gz.age"
    fi
    USED_NAMES="${USED_NAMES}"$'\n'"${name}"

    log "workspace ${owner}/${wsname}: archiving ${vol}"
    rc=0
    err="$(docker run --rm --network none -e "HOST_UID=${HOST_UID_VAL}" -e "HOST_GID=${HOST_GID_VAL}" \
        -v "${vol}:/src:ro" -v "${STAGE}:/out" -v "${STAGE}/excludes.txt:/excl/excludes.txt:ro" \
        "${TOOLS_IMAGE}" sh -c "${TAR_SCRIPT}" sh "${name}" "${RECIPIENTS[@]}" 2>&1)" || rc=$?
    status=ok
    warn=""
    case "${rc}" in
      0) ;;
      10) status=ok_with_warnings; warn="files changed while reading (crash-consistent copy)" ;;
      11) record_failure "${name}" tar "tar failed: ${err}"; continue ;;
      12) record_failure "${name}" encrypt "age failed: ${err}"; continue ;;
      *) record_failure "${name}" archive "helper failed (exit ${rc}): ${err}"; continue ;;
    esac
    if ! hash_staged "${name}"; then
      record_failure "${name}" hash "could not hash ${name}"
      continue
    fi
    add_item "${name}" workspace "${owner}" "${wsname}" "${wsid}" "${vol}" "${H_SHA}" "${H_BYTES}" "${status}" "${warn}"
    log "workspace ${owner}/${wsname}: ${H_BYTES} bytes (${status})"
  done <<EOF
${vols}
EOF
}

# ---------------------------------------------------------------------------
# Step g: upload (object-creation calls only)
# ---------------------------------------------------------------------------
AWS_DOCKER_ARGS=(run --rm -v "${STAGE}:/staging:ro"
  -e AWS_CONFIG_FILE=/dev/null -e AWS_SHARED_CREDENTIALS_FILE=/dev/null
  -e "AWS_DEFAULT_REGION=${REGION}" -e AWS_PAGER= -e AWS_MAX_ATTEMPTS=5)
if [[ -n "${DOCKER_NETWORK}" ]]; then
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="--network"
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="${DOCKER_NETWORK}"
fi
if [[ "${USE_ROLE}" != true ]]; then
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="-e"
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="AWS_ACCESS_KEY_ID"
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="-e"
  AWS_DOCKER_ARGS[${#AWS_DOCKER_ARGS[@]}]="AWS_SECRET_ACCESS_KEY"
fi
AWS_CLI_ARGS=()
if [[ -n "${ENDPOINT_URL}" ]]; then
  AWS_CLI_ARGS[0]="--endpoint-url"
  AWS_CLI_ARGS[1]="${ENDPOINT_URL}"
fi

aws_cli() {
  (
    if [[ "${USE_ROLE}" != true ]]; then
      export AWS_ACCESS_KEY_ID="${BACKUP_AWS_ACCESS_KEY_ID}"
      export AWS_SECRET_ACCESS_KEY="${BACKUP_AWS_SECRET_ACCESS_KEY}"
    fi
    exec docker "${AWS_DOCKER_ARGS[@]}" "${AWS_CLI_IMAGE}" ${AWS_CLI_ARGS[@]+"${AWS_CLI_ARGS[@]}"} "$@"
  )
}

UP_ERR=""
upload_file() { # file bytes
  local file="$1" bytes="$2"
  if [[ "${bytes}" -le "${SINGLE_PUT_MAX}" ]]; then
    UP_ERR="$(aws_cli s3api put-object --bucket "${BUCKET}" --key "${KEY_PREFIX}${file}" \
      --body "/staging/${file}" --checksum-algorithm SHA256 --if-none-match '*' --no-cli-pager 2>&1 >/dev/null)"
  else
    # --no-overwrite makes the CLI send If-None-Match on CompleteMultipartUpload; the
    # MinIO trace showed it adds no list/head/get calls (see README, step 8).
    UP_ERR="$(aws_cli s3 cp --only-show-errors --checksum-algorithm SHA256 --no-overwrite \
      "/staging/${file}" "s3://${BUCKET}/${KEY_PREFIX}${file}" 2>&1 >/dev/null)"
  fi
}

do_upload_items() {
  local i
  i=0
  while [[ "${i}" -lt "${N_ITEMS}" ]]; do
    log "uploading ${ITEM_FILE[$i]} (${ITEM_BYTES[$i]} bytes)"
    if upload_file "${ITEM_FILE[$i]}" "${ITEM_BYTES[$i]}"; then
      if [[ "${i}" -eq "${DB_ITEM_INDEX}" && -n "${DB_DUMP_PATH}" && "${KEEP_LOCAL_DUMP}" != true ]]; then
        rm -f "${DB_DUMP_PATH}" && log "removed local plaintext dump ${DB_DUMP_PATH}"
      fi
    else
      ITEM_INCLUDE[i]=0
      record_failure "${ITEM_FILE[$i]}" upload "${UP_ERR}"
    fi
    i=$((i + 1))
  done
}

# ---------------------------------------------------------------------------
# Step h: manifest (written after all items; uploaded LAST)
# ---------------------------------------------------------------------------
write_manifest() {
  local m="${STAGE}/manifest.json" i first sep k
  {
    printf '{\n'
    printf '  "schema": 1,\n'
    printf '  "script_version": "%s",\n' "$(jesc "${SCRIPT_VERSION}")"
    printf '  "host_id": "%s",\n' "$(jesc "${HOST_ID}")"
    printf '  "run_id": "%s",\n' "$(jesc "${RUN_ID}")"
    printf '  "bucket": "%s",\n' "$(jesc "${BUCKET}")"
    printf '  "prefix": "%s",\n' "$(jesc "${KEY_PREFIX}")"
    printf '  "started_at": "%s",\n' "${STARTED_AT}"
    printf '  "finished_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '  "encryption": {"tool": "age", "recipients": ['
    sep=""
    for k in "${RECIPIENTS[@]}"; do printf '%s"%s"' "${sep}" "$(jesc "${k}")"; sep=", "; done
    printf ']},\n'
    printf '  "default_excludes": ['
    sep=""
    for k in "${DEFAULT_EXCLUDES[@]}"; do printf '%s"%s"' "${sep}" "$(jesc "${k}")"; sep=", "; done
    printf '],\n'
    printf '  "items": ['
    first=true
    i=0
    while [[ "${i}" -lt "${N_ITEMS}" ]]; do
      if [[ "${ITEM_INCLUDE[$i]}" -eq 1 ]]; then
        [[ "${first}" == true ]] || printf ','
        first=false
        printf '\n    {"file": "%s", "kind": "%s", "owner": "%s", "workspace": "%s", "workspace_id": "%s", "volume": "%s", "bytes": %s, "sha256": "%s", "status": "%s", "warning": "%s"}' \
          "$(jesc "${ITEM_FILE[$i]}")" "${ITEM_KIND[$i]}" "$(jesc "${ITEM_OWNER[$i]}")" "$(jesc "${ITEM_WS[$i]}")" \
          "$(jesc "${ITEM_WSID[$i]}")" "$(jesc "${ITEM_VOL[$i]}")" "${ITEM_BYTES[$i]}" "${ITEM_SHA[$i]}" \
          "${ITEM_STATUS[$i]}" "$(jesc "${ITEM_WARN[$i]}")"
      fi
      i=$((i + 1))
    done
    [[ "${first}" == true ]] || printf '\n  '
    printf '],\n'
    printf '  "skipped_unmarked": %s,\n' "${SKIPPED_UNMARKED}"
    printf '  "failures": ['
    i=0
    while [[ "${i}" -lt "${N_FAIL}" ]]; do
      [[ "${i}" -eq 0 ]] || printf ','
      printf '\n    {"item": "%s", "stage": "%s", "message": "%s"}' \
        "$(jesc "${FAIL_ITEM[$i]}")" "$(jesc "${FAIL_STAGE[$i]}")" "$(jesc "${FAIL_MSG[$i]}")"
      i=$((i + 1))
    done
    [[ "${N_FAIL}" -eq 0 ]] || printf '\n  '
    printf ']\n'
    printf '}\n'
  } > "${m}"
  chmod 600 "${m}"
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
log "run ${RUN_ID} -> ${RUN_URI}$([[ "${DRY_RUN}" == true ]] && echo ' (dry-run)')"

[[ "${INCLUDE_DB}" == true ]] && do_db
do_workspaces

if [[ "${DRY_RUN}" == true ]]; then
  write_manifest
  log "dry-run: nothing uploaded; staging kept at ${STAGE}"
  echo "BACKUP_S3_RUN=${RUN_URI}"
  echo "BACKUP_S3_STATUS=dry-run"
  [[ "${N_FAIL}" -eq 0 ]] && exit 0 || exit 1
fi

do_upload_items
write_manifest
log "uploading manifest.json"
mrc=0
UP_ERR="$(aws_cli s3api put-object --bucket "${BUCKET}" --key "${KEY_PREFIX}manifest.json" \
  --body "/staging/manifest.json" --checksum-algorithm SHA256 --if-none-match '*' --no-cli-pager 2>&1 >/dev/null)" || mrc=$?
if [[ "${mrc}" -ne 0 ]]; then
  logerr "ERROR: manifest upload failed: $(shorten "${UP_ERR}")"
  echo "BACKUP_S3_RUN=${RUN_URI}"
  echo "BACKUP_S3_STATUS=failed"
  exit 3
fi

echo "BACKUP_S3_RUN=${RUN_URI}"
if [[ "${N_FAIL}" -gt 0 ]]; then
  echo "BACKUP_S3_STATUS=partial"
  exit 1
fi
echo "BACKUP_S3_STATUS=ok"
exit 0
