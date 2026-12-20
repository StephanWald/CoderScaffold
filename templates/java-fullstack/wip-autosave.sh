#!/usr/bin/env bash
# wip-autosave.sh — snapshot unpushed Git work and push it to refs/wip/...
#
# CANONICAL COPY. The workspace templates (templates/*/wip-autosave.sh) and the
# private bbj-base module / template-dev copies are byte-identical copies of this
# file: after editing it, refresh them with `cp` (a cmp gate checks this).
#
# The Coder agent runs this as a coder_script every 8 hours and when the
# workspace stops. The agent hands the script text to the user's shell with -c,
# so the shebang is ignored: the script must not use $0 or BASH_SOURCE. It
# ALWAYS exits 0, because a failed auto-save must never fail a workspace start,
# stop or cron run.
#
# For every Git repository under ~ that has uncommitted changes or unpushed
# commits, it builds a snapshot commit in a TEMPORARY index on top of HEAD and
# force-pushes it to  refs/wip/OWNER/WORKSPACE/BRANCH  (detached HEAD:
# BRANCH = detached-SHORTSHA) on the repository's remote. Your branches, real
# index, working tree and stash are never touched. .gitignore is respected;
# .env*, *.pem, *.key, id_*, *credentials*, *secret* and files over
# WIP_MAX_FILE_MB are excluded and logged. Repos without a remote, or without
# push access, are skipped with a log line. Own wip refs are deleted once they
# are reachable from a remote branch, or after WIP_MAX_AGE_DAYS.
#
# Environment (all optional):
#   WIP_ROOT          directory to scan                      (default $HOME)
#   WIP_MAX_DEPTH     scan depth for .git directories        (default 4)
#   WIP_MAX_FILE_MB   exclude changed files larger than this (default 10)
#   WIP_MAX_AGE_DAYS  delete own wip refs older than this    (default 30)
#   WIP_PUSH_TIMEOUT  seconds per git push                   (default 90)
#   WIP_DRY_RUN       1 = report only, push and write nothing
#   CODER_WORKSPACE_OWNER_NAME / CODER_WORKSPACE_NAME identify the ref
#
# Log lines start with "wip-autosave: " and one of PUSHED, SKIP, CLEAN,
# EXCLUDED, DELETED, WARN.

set -u
export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0

WIP_ROOT="${WIP_ROOT:-$HOME}"
WIP_MAX_DEPTH="${WIP_MAX_DEPTH:-4}"
WIP_MAX_FILE_MB="${WIP_MAX_FILE_MB:-10}"
WIP_MAX_AGE_DAYS="${WIP_MAX_AGE_DAYS:-30}"
WIP_PUSH_TIMEOUT="${WIP_PUSH_TIMEOUT:-90}"
WIP_DRY_RUN="${WIP_DRY_RUN:-0}"

EMPTY_TREE="4b825dc642cb6eb9a060e54bf8d69288fbee4904"
TMP_ROOT=""

log() { echo "wip-autosave: $*"; }

# Reduce a name to ref-safe characters.
refsafe() {
  local s
  s="$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '_')"
  s="${s#.}"
  [ -n "$s" ] || s="unknown"
  printf '%s' "$s"
}

# timeout(1) when available (GNU coreutils), else run without.
with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$WIP_PUSH_TIMEOUT" "$@"
  else
    "$@"
  fi
}

# Is this basename one of the never-include secret patterns? (case-insensitive)
is_secret_name() {
  local b
  b="$(printf '%s' "${1##*/}" | tr '[:upper:]' '[:lower:]')"
  case "$b" in
    .env* | *.pem | *.key | id_* | *credentials* | *secret*) return 0 ;;
  esac
  return 1
}

file_size() {
  stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || echo 0
}

# Delete our own wip refs that are reachable from a remote branch or too old.
# $1 repo  $2 remote  $3 ref just handled (kept)
cleanup_refs() {
  local repo="$1" remote="$2" keep="$3" prefix ref sha cdate now age_limit lsrc reason
  prefix="refs/wip/${OWNER}/${WS}/"
  now="$(date +%s)"
  age_limit=$((WIP_MAX_AGE_DAYS * 86400))
  while IFS=' ' read -r ref sha cdate; do
    [ -n "$ref" ] || continue
    [ "$ref" = "$keep" ] && continue
    reason=""
    if [ -n "$(git -C "$repo" for-each-ref --count=1 --contains "$sha" refs/remotes 2>/dev/null </dev/null)" ]; then
      reason="reachable from a remote branch"
    elif [ "$((now - cdate))" -ge "$age_limit" ] 2>/dev/null; then
      reason="age > ${WIP_MAX_AGE_DAYS}d"
    fi
    [ -n "$reason" ] || continue
    if [ "$WIP_DRY_RUN" = "1" ]; then
      log "SKIP dry-run: would delete $ref ($reason) in $repo"
      continue
    fi
    if with_timeout git -C "$repo" push --no-verify --quiet "$remote" ":$ref" </dev/null >/dev/null 2>&1; then
      git -C "$repo" update-ref -d "$ref" 2>/dev/null
      log "DELETED $ref in $repo ($reason)"
    else
      # remote ref already gone? then drop the local mirror too
      lsrc=0
      with_timeout git -C "$repo" ls-remote --exit-code "$remote" "$ref" </dev/null >/dev/null 2>&1 || lsrc=$?
      if [ "$lsrc" -eq 2 ]; then
        git -C "$repo" update-ref -d "$ref" 2>/dev/null
        log "DELETED $ref in $repo ($reason; remote ref already absent)"
      else
        log "WARN could not delete $ref on $remote in $repo"
      fi
    fi
  done < <(git -C "$repo" for-each-ref --format='%(refname) %(objectname) %(committerdate:unix)' "$prefix" 2>/dev/null </dev/null)
}

process_repo() {
  local repo="$1"
  local gitdir branch head_sha head_tree remote sha7 ref idx tmpd
  local tree snap msg line p sz reason ident_args
  local -a excl_literal=() reset_paths=()

  gitdir="$(git -C "$repo" rev-parse --absolute-git-dir 2>/dev/null </dev/null)" || {
    log "SKIP $repo (not a usable git repository)"
    return 0
  }

  # Branch / HEAD
  head_sha="$(git -C "$repo" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null </dev/null || true)"
  branch="$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null </dev/null || true)"
  if [ -z "$branch" ]; then
    [ -n "$head_sha" ] || { log "SKIP $repo (no HEAD)"; return 0; }
    sha7="$(git -C "$repo" rev-parse --short "$head_sha" 2>/dev/null </dev/null)"
    branch="detached-${sha7}"
  fi
  ref="refs/wip/${OWNER}/${WS}/${branch}"
  if ! git check-ref-format "$ref" 2>/dev/null; then
    log "SKIP $repo (branch '$branch' does not form a valid ref name)"
    return 0
  fi

  # Remote: the branch's upstream remote, else origin, else the first remote.
  remote="$(git -C "$repo" config --get "branch.${branch}.remote" 2>/dev/null </dev/null || true)"
  if [ -z "$remote" ] || [ "$remote" = "." ]; then
    if git -C "$repo" remote 2>/dev/null </dev/null | grep -qx origin; then
      remote="origin"
    else
      remote="$(git -C "$repo" remote 2>/dev/null </dev/null | head -n1)"
    fi
  fi
  if [ -z "$remote" ]; then
    log "SKIP $repo (no git remote configured)"
    return 0
  fi

  tmpd="$(mktemp -d "${TMP_ROOT}/repo.XXXXXX" 2>/dev/null)" || { log "WARN $repo: no temp dir"; return 0; }
  idx="$tmpd/index"

  if [ -n "$head_sha" ]; then
    head_tree="$(git -C "$repo" rev-parse "${head_sha}^{tree}" 2>/dev/null </dev/null)"
  else
    head_tree="$EMPTY_TREE"
  fi

  # Seed the TEMPORARY index: a read-only copy of the real index (keeps stat
  # data, so unchanged files are not re-hashed), else HEAD, else empty.
  if [ -f "$gitdir/index" ] && cp "$gitdir/index" "$idx" 2>/dev/null; then
    :
  elif [ -n "$head_sha" ]; then
    GIT_INDEX_FILE="$idx" git -C "$repo" read-tree "$head_sha" 2>/dev/null </dev/null || { log "WARN $repo: read-tree failed"; rm -rf "$tmpd"; return 0; }
  else
    GIT_INDEX_FILE="$idx" git -C "$repo" read-tree --empty 2>/dev/null </dev/null || { log "WARN $repo: read-tree failed"; rm -rf "$tmpd"; return 0; }
  fi

  # Changed paths = untracked + modified-in-worktree + staged-vs-HEAD. From them
  # pick the ones that must never be included.
  {
    GIT_INDEX_FILE="$idx" git -C "$repo" ls-files -z --others --exclude-standard 2>/dev/null </dev/null
    GIT_INDEX_FILE="$idx" git -C "$repo" ls-files -z --modified 2>/dev/null </dev/null
    if [ -n "$head_sha" ]; then
      GIT_INDEX_FILE="$idx" git -C "$repo" diff-index --cached --name-only -z "$head_sha" 2>/dev/null </dev/null
    fi
  } > "$tmpd/changed.nul"

  while IFS= read -r -d '' p; do
    [ -n "$p" ] || continue
    reason=""
    case "$p" in
      */)
        # untracked nested repository: never snapshot as a gitlink
        excl_literal+=("${p%/}")
        log "EXCLUDED $repo/${p} (nested git repository)"
        continue
        ;;
    esac
    if is_secret_name "$p"; then
      reason="secret-pattern filename"
    elif [ -f "$repo/$p" ] && [ ! -L "$repo/$p" ]; then
      sz="$(file_size "$repo/$p")"
      if [ "${sz:-0}" -gt $((WIP_MAX_FILE_MB * 1048576)) ] 2>/dev/null; then
        reason="larger than ${WIP_MAX_FILE_MB} MB"
      fi
    fi
    if [ -n "$reason" ]; then
      excl_literal+=("$p")
      reset_paths+=("$p")
      log "EXCLUDED $repo/$p ($reason)"
    fi
  done < "$tmpd/changed.nul"

  # A secret or oversized blob may already be STAGED in the copied index: put
  # those paths back to their HEAD state so the snapshot can never carry them.
  if [ "${#reset_paths[@]}" -gt 0 ]; then
    for p in "${reset_paths[@]}"; do
      line=""
      if [ -n "$head_sha" ]; then
        line="$(git -C "$repo" ls-tree -z "$head_sha" -- "$p" 2>/dev/null </dev/null | tr '\0' '\n')"
      fi
      if [ -n "$line" ]; then
        # ls-tree: "<mode> <type> <sha>\t<path>"  ->  index-info: "<mode> <sha>\t<path>"
        printf '%s\n' "$line" | awk -F'\t' '{split($1, a, " "); printf "%s %s\t%s\n", a[1], a[3], $2}' \
          | GIT_INDEX_FILE="$idx" git -C "$repo" update-index --index-info 2>/dev/null
      else
        GIT_INDEX_FILE="$idx" git -C "$repo" update-index --force-remove -- "$p" 2>/dev/null </dev/null
      fi
    done
  fi

  # Stage everything else from the working tree into the TEMPORARY index only.
  {
    printf '%s\0' '.'
    printf '%s\0' ':(exclude,glob,icase)**/.env*' ':(exclude,glob,icase)**/*.pem' ':(exclude,glob,icase)**/*.key' \
      ':(exclude,glob,icase)**/id_*' ':(exclude,glob,icase)**/*credentials*' ':(exclude,glob,icase)**/*secret*'
    if [ "${#excl_literal[@]}" -gt 0 ]; then
      for p in "${excl_literal[@]}"; do printf '%s\0' ":(exclude,literal)$p"; done
    fi
  } > "$tmpd/pathspec.nul"
  if ! GIT_INDEX_FILE="$idx" git -C "$repo" add -A --pathspec-from-file="$tmpd/pathspec.nul" --pathspec-file-nul >/dev/null 2>"$tmpd/add.err" </dev/null; then
    log "WARN $repo: could not stage snapshot: $(head -n1 "$tmpd/add.err")"
    rm -rf "$tmpd"
    return 0
  fi
  tree="$(GIT_INDEX_FILE="$idx" git -C "$repo" write-tree 2>/dev/null </dev/null)" || {
    log "WARN $repo: write-tree failed"
    rm -rf "$tmpd"
    return 0
  }

  snap=""
  if [ "$tree" != "$head_tree" ]; then
    # Reuse the previous snapshot commit when nothing changed since (same tree,
    # same parent): keeps the ref stable instead of minting a new commit.
    local prev prev_tree prev_parent
    prev="$(git -C "$repo" rev-parse --verify -q "$ref" 2>/dev/null </dev/null || true)"
    if [ -n "$prev" ]; then
      prev_tree="$(git -C "$repo" rev-parse "${prev}^{tree}" 2>/dev/null </dev/null || true)"
      prev_parent="$(git -C "$repo" rev-parse -q --verify "${prev}^" 2>/dev/null </dev/null || true)"
      if [ "$prev_tree" = "$tree" ] && [ "$prev_parent" = "$head_sha" ]; then
        snap="$prev"
      fi
    fi
    if [ -z "$snap" ]; then
      ident_args=()
      if ! git -C "$repo" var GIT_AUTHOR_IDENT >/dev/null 2>&1 </dev/null || ! git -C "$repo" var GIT_COMMITTER_IDENT >/dev/null 2>&1 </dev/null; then
        ident_args=(-c "user.name=Coder WIP auto-save" -c "user.email=wip-autosave@localhost")
      fi
      msg="WIP auto-save ${OWNER}/${WS} ${branch} at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      if [ -n "$head_sha" ]; then
        snap="$(git -C "$repo" ${ident_args[@]+"${ident_args[@]}"} -c commit.gpgSign=false commit-tree "$tree" -p "$head_sha" -m "$msg" 2>/dev/null </dev/null || true)"
      else
        snap="$(git -C "$repo" ${ident_args[@]+"${ident_args[@]}"} -c commit.gpgSign=false commit-tree "$tree" -m "$msg" 2>/dev/null </dev/null || true)"
      fi
      if [ -z "$snap" ]; then
        log "WARN $repo: could not create the snapshot commit"
        rm -rf "$tmpd"
        return 0
      fi
    fi
  elif [ -n "$head_sha" ] && [ -n "$(git -C "$repo" rev-list -n1 "$head_sha" --not --remotes 2>/dev/null </dev/null)" ]; then
    # clean tree, but commits that no remote-tracking ref has
    snap="$head_sha"
  fi

  rm -rf "$tmpd"

  if [ -z "$snap" ]; then
    log "CLEAN $repo ($branch)"
    cleanup_refs "$repo" "$remote" ""
    return 0
  fi

  if [ "$WIP_DRY_RUN" = "1" ]; then
    log "SKIP dry-run: would push $snap to $remote $ref ($repo)"
    cleanup_refs "$repo" "$remote" "$ref"
    return 0
  fi

  if with_timeout git -C "$repo" push --no-verify --force --quiet "$remote" "${snap}:${ref}" </dev/null >/dev/null 2>"$TMP_ROOT/push.err"; then
    git -C "$repo" update-ref "$ref" "$snap" 2>/dev/null
    log "PUSHED $repo ($branch) -> $remote $ref ${snap}"
  else
    log "WARN push failed for $repo ($branch) to $remote: $(head -n1 "$TMP_ROOT/push.err" 2>/dev/null)"
  fi
  cleanup_refs "$repo" "$remote" "$ref"
  return 0
}

main() {
  command -v git >/dev/null 2>&1 || { log "SKIP git is not installed"; return 0; }
  OWNER="$(refsafe "${CODER_WORKSPACE_OWNER_NAME:-$(id -un 2>/dev/null)}")"
  WS="$(refsafe "${CODER_WORKSPACE_NAME:-$(hostname 2>/dev/null)}")"

  # One run at a time (optional: flock may be missing).
  if command -v flock >/dev/null 2>&1; then
    local lockfile
    lockfile="${XDG_RUNTIME_DIR:-/tmp}/wip-autosave-$(id -u).lock"
    if ( : > "$lockfile" ) 2>/dev/null; then
      exec 9>"$lockfile"
      if ! flock -n 9; then
        log "SKIP another wip-autosave run is active"
        return 0
      fi
    fi
  fi

  TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wip-autosave.XXXXXX" 2>/dev/null)" || { log "WARN no temp dir"; return 0; }
  trap 'rm -rf "$TMP_ROOT"' EXIT

  [ -d "$WIP_ROOT" ] || { log "SKIP $WIP_ROOT is not a directory"; return 0; }

  find "$WIP_ROOT" -maxdepth "$WIP_MAX_DEPTH" \
    \( -name .cache -o -name .claude-shared -o -name .local -o -name .npm -o -name node_modules \
       -o -name .m2 -o -name .gradle -o -name .pub-cache -o -name .cargo -o -name .rustup -o -name .casefold \) -prune \
    -o -type d -name .git -print -prune 2>/dev/null | sort > "$TMP_ROOT/repos.txt"

  local gd repo n=0
  while IFS= read -r gd <&3; do
    repo="$(dirname "$gd")"
    n=$((n + 1))
    process_repo "$repo" || true
  done 3< "$TMP_ROOT/repos.txt"
  log "done: scanned $n repositories under $WIP_ROOT"
  return 0
}

main "$@" || true
exit 0
