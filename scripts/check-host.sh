#!/usr/bin/env bash
# scripts/check-host.sh — Read-only check that the Coder data lives on a different filesystem than /
#
# Usage: scripts/check-host.sh [--data-dir PATH] [-h|--help]
#
# See README "Partitioning a new host (separate data volume)". Checks:
#   A. CODER_DATA_DIR (from .env or the environment; --data-dir overrides both) exists
#      and is on a different filesystem than /. Also warns when it is /usr or below it.
#   B. Docker's data-root (docker info) is on a different filesystem than / and not
#      under /usr. Named volumes (database, workspace homes) live there.
#   C. With the containerd image store only: containerd's root (default
#      /var/lib/containerd) is on a different filesystem than / and not under /usr.
#      Images and container layers live there; data-root does not move them.
# Docker paths that are not visible from this host (Docker Desktop VM, remote
# daemon) are reported as INFO and are never a failure.
#
# Output: one finding per line, starting with OK:, INFO:, WARN: or ERROR:, then a final
#   CHECK_HOST_STATUS=ok|warn|error
#
# Exit codes:
#   0  — everything OK (INFO lines allowed)
#   1  — at least one WARN
#   2  — ERROR: usage error, or CODER_DATA_DIR does not exist
#
# Never changes anything, never prompts; safe for cron and update hooks.
# Bash 3.2 compatible (macOS /bin/bash).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"
}

# ---------------------------------------------------------------------------
# Arguments (before .env, so --help and usage errors never depend on it)
# ---------------------------------------------------------------------------
HAVE_ARG_DIR=0
ARG_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --data-dir)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --data-dir needs a PATH" >&2; usage >&2; exit 2
      fi
      HAVE_ARG_DIR=1; ARG_DIR="$2"; shift ;;
    --data-dir=*) HAVE_ARG_DIR=1; ARG_DIR="${1#--data-dir=}" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Report helpers: highest severity wins (OK/INFO 0, WARN 1, ERROR 2)
# ---------------------------------------------------------------------------
RC=0
report() { # LEVEL message
  printf '%s: %s\n' "$1" "$2"
  case "$1" in
    WARN)  [[ "${RC}" -lt 1 ]] && RC=1 ;;
    ERROR) RC=2 ;;
  esac
  return 0
}

finish() {
  case "${RC}" in
    0) echo "CHECK_HOST_STATUS=ok" ;;
    1) echo "CHECK_HOST_STATUS=warn" ;;
    *) echo "CHECK_HOST_STATUS=error" ;;
  esac
  exit "${RC}"
}

# ---------------------------------------------------------------------------
# Source .env — canonical set -a pattern (safe on values with spaces or $)
# ---------------------------------------------------------------------------
ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
else
  report INFO ".env not found at ${ENV_FILE}; using the environment and defaults"
fi
if [[ "${HAVE_ARG_DIR}" -eq 1 ]]; then
  CODER_DATA_DIR="${ARG_DIR}"
fi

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

# ---------------------------------------------------------------------------
# Filesystem helpers
# ---------------------------------------------------------------------------
# Mount point of a path: field 6 onward of line 2 of `df -P`, joined with single
# spaces (mount points can contain spaces). Same on macOS and Linux.
mount_of() {
  df -P "$1" 2>/dev/null | awk 'NR==2 { s=$6; for (i=7; i<=NF; i++) s = s " " $i; print s }'
}

under_usr() { # path -> 0 when the path is /usr or below it
  case "$1" in
    /usr | /usr/*) return 0 ;;
  esac
  return 1
}

ROOT_MOUNT="$(mount_of /)"
if [[ -z "${ROOT_MOUNT}" ]]; then
  report ERROR "cannot determine the filesystem of / (df -P / failed)"
  finish
fi

# Compare one existing directory with / and report under the given label.
# $1 = label ("CODER_DATA_DIR", "Docker data-root", "containerd root"), $2 = path,
# $3 = optional extra sentence appended to the WARN
compare_with_root() {
  local label="$1" p="$2" extra="${3:-}" m
  m="$(mount_of "${p}")"
  if [[ -z "${m}" ]]; then
    report WARN "${label} ${p}: cannot determine its filesystem (df -P failed)"
  elif [[ "${m}" == "${ROOT_MOUNT}" ]]; then
    report WARN "${label} ${p} is on the same filesystem as / (mount point ${m}); put it on a dedicated data volume, see README \"Partitioning a new host\".${extra:+ ${extra}}"
  else
    report OK "${label} ${p} is on its own filesystem (mount point ${m}, not ${ROOT_MOUNT})"
  fi
}

warn_if_under_usr() { # label path
  if under_usr "$2"; then
    report WARN "$1 ${2} is under /usr, which is OS-managed program data; use /srv/coder instead, see README \"Partitioning a new host\""
  fi
}

if [[ "$(uname -s 2>/dev/null)" == "Darwin" ]]; then
  report INFO "macOS: Docker Desktop keeps its data inside its own VM, so Docker paths below may not be visible from the host"
fi

# ---------------------------------------------------------------------------
# Check A: CODER_DATA_DIR
# ---------------------------------------------------------------------------
if [[ -z "${CODER_DATA_DIR:-}" ]]; then
  report INFO "CODER_DATA_DIR is unset, so the repo checkout ${DATA_DIR} is the data location (backups in ${BACKUP_DIR})"
else
  report INFO "CODER_DATA_DIR resolves to ${DATA_DIR} (backups in ${BACKUP_DIR})"
fi
warn_if_under_usr "CODER_DATA_DIR" "${DATA_DIR}"
if [[ ! -d "${DATA_DIR}" ]]; then
  report ERROR "CODER_DATA_DIR ${DATA_DIR} does not exist; is the data volume mounted?"
else
  compare_with_root "CODER_DATA_DIR" "${DATA_DIR}"
fi

# ---------------------------------------------------------------------------
# Check B: Docker data-root
# ---------------------------------------------------------------------------
DOCKER_OK=0
DOCKER_ROOT=""
if ! command -v docker >/dev/null 2>&1; then
  report WARN "Docker data-root: docker is not on PATH, cannot check"
elif ! DOCKER_ROOT="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)" || [[ -z "${DOCKER_ROOT}" ]]; then
  report WARN "Docker data-root: 'docker info' failed or printed nothing, cannot check"
else
  DOCKER_OK=1
  warn_if_under_usr "Docker data-root" "${DOCKER_ROOT}"
  if [[ ! -d "${DOCKER_ROOT}" ]]; then
    report INFO "Docker data-root ${DOCKER_ROOT} is not visible on this host (Docker Desktop VM or remote daemon); skipped"
  else
    compare_with_root "Docker data-root" "${DOCKER_ROOT}"
  fi
fi

# ---------------------------------------------------------------------------
# Check C: containerd root (only with the containerd image store)
# ---------------------------------------------------------------------------
# First top-level `root = "..."` of /etc/containerd/config.toml (before the first
# [section] header, comments ignored); /var/lib/containerd when absent.
containerd_root() {
  local cfg="/etc/containerd/config.toml" line v r=""
  if [[ -r "${cfg}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      line="${line#"${line%%[![:space:]]*}"}"
      case "${line}" in
        "" | "#"*) continue ;;
        "["*) break ;;
        root=* | root[[:space:]]*=*)
          v="${line#*=}"
          v="${v#"${v%%[![:space:]]*}"}"
          case "${v}" in
            \"*) v="${v#\"}"; v="${v%%\"*}" ;;
            \'*) v="${v#\'}"; v="${v%%\'*}" ;;
            *)   v="${v%%[[:space:]#]*}" ;;
          esac
          r="${v}"
          break ;;
      esac
    done < "${cfg}"
  fi
  [[ -n "${r}" ]] || r="/var/lib/containerd"
  printf '%s\n' "${r}"
}

if [[ "${DOCKER_OK}" -eq 1 ]]; then
  DRIVER_STATUS="$(docker info -f '{{json .DriverStatus}}' 2>/dev/null || true)"
  case "${DRIVER_STATUS}" in
    *io.containerd.snapshotter*)
      CONTAINERD_ROOT="$(containerd_root)"
      warn_if_under_usr "containerd root" "${CONTAINERD_ROOT}"
      if [[ ! -d "${CONTAINERD_ROOT}" ]]; then
        report INFO "containerd root ${CONTAINERD_ROOT} is not visible on this host (Docker Desktop VM or remote daemon); skipped"
      else
        compare_with_root "containerd root" "${CONTAINERD_ROOT}" \
          "With the containerd image store, images and container layers live there and data-root does not move them; set root in /etc/containerd/config.toml."
      fi
      ;;
    *)
      report INFO "containerd root: classic storage driver in use; images stay under Docker data-root"
      ;;
  esac
fi

finish
