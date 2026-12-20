# templates/research/main.tf
# Research workspace template — the python-ai daily-driver for Python-first projects
# PLUS the preinstalled Feynman AI research agent (paper reading, web search, research
# drafting, experiment planning, citations; https://www.feynman.is/).
#
# Provisions Coder workspaces as Docker containers on the host, pre-loaded with:
#   - a build-time-selected CPython (3.14/3.13/3.12/3.11) via uv
#   - ruff/mypy/pytest/ipython pre-baked system-wide
#   - anthropic + claude-agent-sdk importable from the default python
#   - JupyterLab (browser notebook / lab environment)
#   - Node.js LTS (npm/npx) for Claude Code CLI, GSD, and node JSON merges
#   - VS Code (code-server browser) + VS Code Desktop + PyCharm Professional (Gateway)
#   - Claude Code CLI + webforJ MCP, per-owner shared config
#   - GSD (gsd-core)
#   - Feynman (@companion-ai/feynman) — the open-source AI research agent CLI + local
#     workbench, on the system PATH; first-run `feynman setup`, workbench via
#     `feynman serve` + `coder port-forward` (see README)
#   - an OPTIONAL git repo cloned on first start (prompted at creation)
#
# Workspace parameters (prompted in the Coder UI at create time):
#   git_repo      — optional Git URL to clone into the workspace; editors open it
#   python_version — which CPython to install (build-time; changing it rebuilds image)
#
# Requires:
#   - Coder server running (compose.yaml) with /var/run/docker.sock mounted
#   - CODER_ACCESS_URL set to a reachable address (see README ## Workspace Template)
#   - Host /var/run/docker.sock present and accessible (the Coder server compose
#     already ensures this); GID must match docker_group_id variable (default 999)
#
# Resources:
#   coder_agent         — workspace agent (always present; no count)
#   docker_volume       — persistent /home/coder (survives stop/start)
#   docker_image        — workspace image (CPython/tools; cached per python_version)
#   docker_container    — ephemeral workspace container (count = start_count);
#                         mounts host Docker socket for docker-outside-of-docker
#                         (`docker` / `docker compose` available in workspace)
#   module code-server        — browser VS Code (Claude Code extension pre-installed)
#   module vscode-desktop     — local VS Code Desktop via SSH  [LIVE-VERIFY]
#   module jetbrains-gateway  — PyCharm Professional (Gateway)
#   module jupyterlab         — JupyterLab browser app        [LIVE-VERIFY]
#   module claude-code        — Claude Code CLI + auth wiring

terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.20"
    }
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 4.7"
    }
  }
  required_version = ">= 1.9"
}

# ── Variables ─────────────────────────────────────────────────────────────────

variable "docker_socket" {
  default     = ""
  description = "(Optional) Docker socket URI. Defaults to /var/run/docker.sock."
  type        = string
}

# Host Docker socket GID for docker-outside-of-docker access.
# The coder user (the image's final USER) needs to be in the host docker group
# to read/write the socket mounted at /var/run/docker.sock. Discover the correct
# GID on the host with:
#   stat -c '%g' /var/run/docker.sock
# 999 is the standard GID on Debian/Ubuntu Docker Engine installations.
# Docker Desktop (Mac/Windows) uses a different GID — override this variable
# if socket access inside the workspace returns "permission denied".
variable "docker_group_id" {
  default     = "999"
  description = "GID of the host's docker group (used for /var/run/docker.sock access). Discover with: stat -c '%g' /var/run/docker.sock on the host. scripts/push-templates.sh passes the host's docker group GID; never chgrp the socket from a workspace (it is the host's socket)."
  type        = string
}

# Workspace BASE image — pinned default, overridable (D-02). Passed as the
# BASE_IMAGE build arg to the in-template Dockerfile, which layers CPython,
# dev tools, AI SDKs, JupyterLab, and Node.js on top. Pin to a digest for
# production reproducibility:
#   codercom/enterprise-base:ubuntu@sha256:<digest>
variable "workspace_image" {
  default     = "codercom/enterprise-base:ubuntu"
  description = "Base image for the workspace (FROM in the in-template Dockerfile). Python toolchain + AI SDKs are layered on top."
  type        = string
}

variable "anthropic_api_key" {
  description = "Anthropic API key for Claude Code (from console.anthropic.com). Leave empty to use interactive OAuth/subscription login."
  type        = string
  sensitive   = true
  default     = ""
}

# ── Workspace parameters (prompted at create time) ────────────────────────────
#
# coder_parameter is a DATA SOURCE — its `.value` is resolved from the user's
# input when the workspace is created/updated.

# ── Backup + WIP auto-save toggles (quick 261220-a1u) ─────────────────────────
# backup_home (opt-in): the startup_script writes ~/.coder-backup when true and
# removes it when false; the host's scripts/backup-to-s3.sh backs up ONLY home
# volumes holding that marker. A Docker volume label is deliberately NOT used:
# labels cannot be updated in place, so toggling one would replace the volume.
# wip_autosave (opt-out): gates coder_script.wip_autosave (every 8h + on stop).
data "coder_parameter" "backup_home" {
  name         = "backup_home"
  display_name = "Include this workspace's home in backups"
  description  = "Opt in to the host's nightly encrypted off-site backup of /home/coder. Off by default: workspaces are disposable, so push your work to Git. Caches and build output (`node_modules`, `.m2/repository`, `target`, `build`, `dist`, `.venv`, `.cache`, ...) are always skipped; list extra tar exclude patterns in `~/.backupignore`. Takes effect at the next workspace start."
  type         = "bool"
  default      = "false"
  mutable      = true
  icon         = "/emojis/1f4be.png"
  order        = 90
}

data "coder_parameter" "wip_autosave" {
  name         = "wip_autosave"
  display_name = "Auto-save unpushed Git work"
  description  = "Every 8 hours and when the workspace stops, snapshot uncommitted or unpushed work of each Git repo under your home and push it to `refs/wip/OWNER/WORKSPACE/BRANCH` on that repo's remote. Your branches, index, working tree and stash are never touched. `.env*`, `*.pem`, `*.key`, `id_*`, `*credentials*`, `*secret*` and files over 10 MB are never included."
  type         = "bool"
  default      = "true"
  mutable      = true
  icon         = "/icon/git.svg"
  order        = 91
}

# Optional Git repository to clone on first start. Empty = start with an empty
# home. mutable = false: this is a create-time decision (clone-once); changing it
# later would not re-clone an existing checkout, so it is not offered as editable.
data "coder_parameter" "git_repo" {
  name         = "git_repo"
  display_name = "Git repository (optional)"
  description  = "HTTPS or SSH URL of a Git repo to clone into the workspace on first start. Leave blank to start with an empty workspace."
  type         = "string"
  default      = ""
  mutable      = false
  icon         = "/icon/git.svg"
  order        = 1
}

# Python version selection — build-time. The value is passed as the PYTHON_VERSION
# build arg and is part of the image name + triggers, so changing it rebuilds the
# workspace image (mutable = true: editable on a workspace update, which triggers
# that rebuild). Other versions remain available at runtime via `uv python install`.
data "coder_parameter" "python_version" {
  name         = "python_version"
  display_name = "Python version"
  description  = "CPython version to install. Build-time selection — changing it rebuilds the workspace image. Other versions are available at runtime via `uv python install`."
  type         = "string"
  default      = "3.14"
  mutable      = true
  icon         = "/icon/python.svg"
  order        = 2

  option {
    name  = "Python 3.14"
    value = "3.14"
  }
  option {
    name  = "Python 3.13"
    value = "3.13"
  }
  option {
    name  = "Python 3.12"
    value = "3.12"
  }
  option {
    name  = "Python 3.11"
    value = "3.11"
  }
}

# ── Providers ─────────────────────────────────────────────────────────────────

provider "docker" {
  host = var.docker_socket != "" ? var.docker_socket : null
}

# ── Data sources ──────────────────────────────────────────────────────────────

data "coder_provisioner" "me" {}
data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

locals {
  username = data.coder_workspace_owner.me.name

  # Per-owner Claude config volume name, keyed on the immutable owner UUID (a
  # rename never changes it). Intentionally NOT a Terraform resource — see the
  # docker_container mount below. Docker auto-creates it on first start and never
  # auto-removes it, so it survives workspace deletion (D-03).
  claude_volume_name = "coder-${data.coder_workspace_owner.me.id}-claude"

  # Project folder derivation from the optional git_repo parameter.
  # basename() on a Git URL yields "<repo>.git"; strip the suffix for the dir.
  # When no repo is given, editors open the home directory.
  repo_url       = data.coder_parameter.git_repo.value
  repo_name      = local.repo_url != "" ? replace(basename(local.repo_url), ".git", "") : ""
  project_folder = local.repo_name != "" ? "/home/coder/${local.repo_name}" : "/home/coder"

  # Claude Code install gate (quick 261219-p0b). Passed to module "claude-code"
  # as pre_install_script: the module's coder-utils wrapper runs it as its own
  # coder_script and makes the install script `coder exp sync want` it, so the
  # official installer starts only after this exits. It waits until the
  # startup_script has replaced ~/.claude with the symlink into the per-owner
  # shared volume — on a fresh home the installer's download into
  # ~/.claude/downloads otherwise lands in a real ~/.claude that the
  # shared-volume migration copies away and rm -rf's mid-download ("Checksum
  # verification failed" / "claude: command not found"). Always exits 0. The
  # 240s cap stays under the 5m default dependency timeout of
  # `coder exp sync start`, so the install script never times out on the gate.
  claude_pre_install_gate = <<-EOT
    #!/bin/bash
    # Wait until the agent startup_script has migrated ~/.claude onto the shared
    # volume (~/.claude is a symlink). Otherwise the installer's download into
    # ~/.claude/downloads races that migration's rm -rf (quick 261219-p0b).
    for i in $(seq 1 240); do [ -L "$HOME/.claude" ] && exit 0; sleep 1; done
    echo "WARN: ~/.claude not symlinked after 240s; installing anyway" >&2
    exit 0
  EOT

  # BBj agent plugin (quick fast-task): the official BASIS plugin bbj@basis-bbj from
  # github.com/BBj-AI/bbj-agent-plugins — docs MCP server "bbj" (mcp.bbj-ai.com, pre-
  # registered public OAuth client; sign in once via /mcp), the bbj-programming and
  # bbj-web-programming skills, and a compile-only check hook (bbjcpl -N, BBj code is
  # never run; finds /opt/bbx by itself). Passed to module "claude-code" as
  # post_install_script, so it runs after the CLI is installed. User scope = the shared
  # per-owner ~/.claude volume: installed once, every workspace of the owner sees it.
  # Idempotent (marketplace add / install exit 0 when already present); always exits 0.
  claude_post_install_bbj_plugin = <<-EOT
    #!/bin/bash
    export PATH="$HOME/.local/bin:$PATH"
    if ! command -v claude >/dev/null 2>&1; then
      echo "WARN: claude not found; skipping the BBj agent plugin" >&2
      exit 0
    fi
    claude plugin marketplace add BBj-AI/bbj-agent-plugins \
      || echo "WARN: could not add the basis-bbj plugin marketplace; continuing" >&2
    claude plugin marketplace update basis-bbj >/dev/null 2>&1 || true
    claude plugin install bbj@basis-bbj --scope user --yes \
      || echo "WARN: could not install bbj@basis-bbj; continuing" >&2
    exit 0
  EOT
}

# ── Workspace agent ───────────────────────────────────────────────────────────
#
# coder_agent has NO count — it must always exist so the token and init_script
# are generated even when the workspace is stopped. (Pitfall 1)

resource "coder_agent" "main" {
  arch = data.coder_provisioner.me.arch
  os   = "linux"

  # The vscode-desktop registry module below provides the folder-aware VS Code
  # Desktop button; disable the agent's built-in one so it isn't shown twice.
  display_apps {
    vscode = false
  }

  startup_script = <<-EOT
    set -e
    # Seed home from /etc/skel on the very first workspace start (idempotent).
    if [ ! -f ~/.init_done ]; then
      cp -rT /etc/skel ~
      touch ~/.init_done
    fi

    # ── Opt-in home backup marker (quick 261220-a1u) ─────────────────────────
    # The host's scripts/backup-to-s3.sh backs up ONLY home volumes holding
    # ~/.coder-backup. The mutable backup_home parameter drives it on every
    # start. WR-03: non-fatal under set -e — warn and continue.
    if [ "${data.coder_parameter.backup_home.value}" = "true" ]; then
      touch "$HOME/.coder-backup" \
        || echo "WARN: could not create ~/.coder-backup; continuing" >&2
    else
      rm -f "$HOME/.coder-backup" \
        || echo "WARN: could not remove ~/.coder-backup; continuing" >&2
    fi

    # ── Claude Code config (per-owner shared volume) ──────────────────────────
    # The shared volume mounts at ~/.claude-shared (neutral path).
    # Symlinks point ~/.claude and ~/.claude.json into it.
    # All steps are idempotent — safe to re-run on every workspace start.
    CLAUDE_SHARED="$HOME/.claude-shared"

    # Fix ownership on first use (volume starts root-owned when empty). Non-fatal
    # under set -e (WR-03): a missing passwordless sudo must not abort startup.
    if [ "$(stat -c '%U' "$CLAUDE_SHARED")" != "coder" ]; then
      sudo chown -R coder:coder "$CLAUDE_SHARED" \
        || echo "WARN: could not chown $CLAUDE_SHARED; continuing" >&2
    fi

    # Create internal directory structure.
    mkdir -p "$CLAUDE_SHARED/dot-claude"

    # Migrate a pre-existing real ~/.claude dir into the shared volume before
    # replacing it with a symlink. Only remove the original if the copy succeeded
    # or the source was empty (never rm -rf after a masked copy failure, WR-01).
    if [ ! -L "$HOME/.claude" ] && [ -e "$HOME/.claude" ]; then
      if cp -an "$HOME/.claude/." "$CLAUDE_SHARED/dot-claude/" 2>/dev/null \
         || [ -z "$(ls -A "$HOME/.claude" 2>/dev/null)" ]; then
        rm -rf "$HOME/.claude"
      fi
    fi

    # Symlink ~/.claude → shared directory.
    ln -sfn "$CLAUDE_SHARED/dot-claude" "$HOME/.claude"

    # Migrate a pre-existing real ~/.claude.json into the shared volume FIRST,
    # before the placeholder can shadow it (CR-01 content preservation).
    if [ ! -L "$HOME/.claude.json" ] && [ -f "$HOME/.claude.json" ]; then
      cp -f "$HOME/.claude.json" "$CLAUDE_SHARED/dot-claude.json"
      rm -f "$HOME/.claude.json"
    fi

    # Initialize ~/.claude.json placeholder only as a last resort.
    if [ ! -f "$CLAUDE_SHARED/dot-claude.json" ]; then
      echo '{}' > "$CLAUDE_SHARED/dot-claude.json"
    fi

    # Symlink ~/.claude.json → shared file.
    ln -sf "$CLAUDE_SHARED/dot-claude.json" "$HOME/.claude.json"

    # ── CLAUDE_CONFIG_DIR — symlink-free config root for Claude Code AND GSD ──
    # The agent env sets CLAUDE_CONFIG_DIR to the PHYSICAL shared dir (not the
    # ~/.claude symlink). GSD >= 1.7.0 refuses to install/update into a
    # symlinked config root (write-confinement guard); the env var hands it —
    # and Claude Code — the resolved path, so /gsd-update works with no flags.
    # With CLAUDE_CONFIG_DIR set, Claude Code reads $CLAUDE_CONFIG_DIR/.claude.json
    # rather than ~/.claude.json: migrate the legacy shared file once, then keep
    # the old location as a symlink so ~/.claude.json and all prior references
    # stay coherent (writes follow the symlink). Idempotent.
    if [ ! -L "$CLAUDE_SHARED/dot-claude.json" ] && [ -f "$CLAUDE_SHARED/dot-claude.json" ] \
       && [ ! -f "$CLAUDE_SHARED/dot-claude/.claude.json" ]; then
      cp -f "$CLAUDE_SHARED/dot-claude.json" "$CLAUDE_SHARED/dot-claude/.claude.json"
    fi
    if [ ! -f "$CLAUDE_SHARED/dot-claude/.claude.json" ]; then
      echo '{}' > "$CLAUDE_SHARED/dot-claude/.claude.json"
    fi
    ln -sf "dot-claude/.claude.json" "$CLAUDE_SHARED/dot-claude.json"

    # ── Claude permissions — force bypassPermissions in every workspace ───────
    # Merges permissions.defaultMode = "bypassPermissions" into the shared Claude
    # Code settings file so `claude` behaves as if launched with
    # --dangerously-skip-permissions in every workspace of THIS owner. Scope: this
    # writes ONLY to $CLAUDE_SHARED/dot-claude/settings.json — the per-owner Docker
    # volume mounted inside workspace containers — never the operator host. Merged
    # with node (guaranteed present in the image) so all other existing settings.json
    # keys are preserved. Idempotent: re-asserts the key on every start. Non-fatal
    # under set -e (WR-03 warn-and-continue): a missing node or a write failure must
    # NEVER abort the startup_script — log and continue.
    if command -v node >/dev/null 2>&1; then
      CLAUDE_SETTINGS="$CLAUDE_SHARED/dot-claude/settings.json" node -e '
        const fs = require("fs");
        const f = process.env.CLAUDE_SETTINGS;
        let cfg = {};
        try { cfg = JSON.parse(fs.readFileSync(f, "utf8") || "{}") || {}; } catch (e) {}
        cfg.permissions = cfg.permissions || {};
        cfg.permissions.defaultMode = "bypassPermissions";
        fs.writeFileSync(f, JSON.stringify(cfg, null, 2) + "\n");
      ' || echo "WARN: could not set Claude bypassPermissions; continuing" >&2
    else
      echo "WARN: node not found; skipping Claude bypassPermissions setup" >&2
    fi

    # ── webforJ MCP server — preconfigure in user-scope Claude config ─────────
    # Registers the hosted webforJ MCP server (https://mcp.webforj.com/mcp) under the
    # top-level "mcpServers" key of the shared ~/.claude.json, so every workspace
    # for this owner has it available out of the box. Merged with node (guaranteed
    # present — Node.js is layered into the workspace image) so existing config and
    # auth are preserved. Idempotent: re-asserts the entry on every start without
    # duplicating. Non-fatal under set -e (WR-03 warn-and-continue): a missing node
    # or a write failure must NEVER abort the startup_script — log and continue.
    if command -v node >/dev/null 2>&1; then
      CLAUDE_JSON="$CLAUDE_SHARED/dot-claude.json" node -e '
        const fs = require("fs");
        const f = process.env.CLAUDE_JSON;
        let cfg = {};
        try { cfg = JSON.parse(fs.readFileSync(f, "utf8") || "{}") || {}; } catch (e) {}
        cfg.mcpServers = cfg.mcpServers || {};
        cfg.mcpServers.webforj = { type: "http", url: "https://mcp.webforj.com/mcp" };
        fs.writeFileSync(f, JSON.stringify(cfg, null, 2) + "\n");
      ' || echo "WARN: could not register webforJ MCP server; continuing" >&2
    else
      echo "WARN: node not found; skipping webforJ MCP registration" >&2
    fi

    # ── Playwright MCP server — preconfigure in user-scope Claude config ───────
    # Registers the Playwright MCP server (npx @playwright/mcp) under the
    # top-level "mcpServers" key of the shared ~/.claude.json, so Claude Code can
    # drive the chromium browser baked into the image for self-serve UI testing.
    # Merged with node (guaranteed present) so existing config/auth are preserved.
    # Idempotent: re-asserts on every start. Non-fatal under set -e (WR-03
    # warn-and-continue): a missing node or a write failure must NEVER abort the
    # startup_script — log and continue.
    if command -v node >/dev/null 2>&1; then
      CLAUDE_JSON="$CLAUDE_SHARED/dot-claude.json" node -e '
        const fs = require("fs");
        const f = process.env.CLAUDE_JSON;
        let cfg = {};
        try { cfg = JSON.parse(fs.readFileSync(f, "utf8") || "{}") || {}; } catch (e) {}
        cfg.mcpServers = cfg.mcpServers || {};
        cfg.mcpServers.playwright = { command: "npx", args: ["-y", "@playwright/mcp@latest", "--browser", "chromium", "--headless"] };
        fs.writeFileSync(f, JSON.stringify(cfg, null, 2) + "\n");
      ' || echo "WARN: could not register Playwright MCP server; continuing" >&2
    else
      echo "WARN: node not found; skipping Playwright MCP registration" >&2
    fi

    # ── MemPalace decommission — drop stale MCP entry + home symlink ──────────
    # MemPalace was removed from the workspace templates. Earlier template
    # versions registered an MCP server entry in the shared per-owner
    # ~/.claude.json; left in place it surfaces as a failed MCP server in every
    # workspace of this owner. Delete that entry, writing ONLY when it was
    # present (idempotent; an unreadable or unparseable file is left untouched),
    # and drop the dangling home-directory symlink. Palace data on the shared
    # volume is never deleted. WR-03: every step is non-fatal under set -e —
    # warn and continue, never abort startup.
    if command -v node >/dev/null 2>&1; then
      CLAUDE_JSON="$CLAUDE_SHARED/dot-claude.json" node -e '
        const fs = require("fs");
        const f = process.env.CLAUDE_JSON;
        let cfg;
        try { cfg = JSON.parse(fs.readFileSync(f, "utf8") || "{}"); } catch (e) { process.exit(0); }
        const s = cfg && cfg.mcpServers;
        if (s && typeof s === "object" && Object.prototype.hasOwnProperty.call(s, "mempalace")) {
          delete s.mempalace;
          fs.writeFileSync(f, JSON.stringify(cfg, null, 2) + "\n");
        }
      ' || echo "WARN: could not remove stale MemPalace MCP entry; continuing" >&2
    fi
    if [ -L "$HOME/.mempalace" ]; then
      rm -f "$HOME/.mempalace" \
        || echo "WARN: could not remove stale ~/.mempalace symlink; continuing" >&2
    fi

    # ── GSD (gsd-core) — install-once into the shared per-owner ~/.claude ────────
    # Idempotent (skip if already installed) and non-fatal (WR-03): a failed or
    # npm-less install must never abort startup.
    if [ ! -e "$HOME/.claude/gsd-core" ]; then
      if command -v npm >/dev/null 2>&1; then
        npx -y @opengsd/gsd-core@latest --claude --global \
          || echo "WARN: GSD install failed; continuing without it" >&2
      else
        echo "WARN: npm not found; skipping GSD install" >&2
      fi
    fi

    # ── Optional project repo clone (git_repo parameter) ──────────────────────
    # Clone the user-supplied repo into the derived project folder on first start.
    # Idempotent: skip if the checkout already exists. Non-fatal (WR-03): a missing
    # git binary or a clone failure must never abort the startup_script.
    PROJECT_DIR="${local.project_folder}"
    GIT_REPO="${local.repo_url}"
    if [ -n "$GIT_REPO" ] && [ ! -e "$PROJECT_DIR/.git" ]; then
      if command -v git >/dev/null 2>&1; then
        git clone "$GIT_REPO" "$PROJECT_DIR" \
          || echo "WARN: git clone of $GIT_REPO failed; continuing" >&2
      else
        echo "WARN: git not found; skipping project clone" >&2
      fi
    fi

    # ── Codex CLI — share config/auth on the per-owner shared volume ──────────
    # Codex config/auth/sessions live at $CLAUDE_SHARED/codex (the same
    # per-owner Docker volume that carries ~/.claude above), so signing in to
    # Codex (ChatGPT sign-in → auth.json) once makes every other workspace of
    # the same owner authenticated. ~/.codex becomes a symlink so the codex
    # CLI works unchanged.
    # WR-01: a pre-existing real ~/.codex is migrated first and removed ONLY
    # if the copy succeeded or the source was empty — a masked copy failure on
    # a non-empty dir must NEVER be followed by rm -rf.
    # WR-03: every step is non-fatal under set -e — warn and continue.
    mkdir -p "$CLAUDE_SHARED/codex" \
      || echo "WARN: could not create $CLAUDE_SHARED/codex; continuing" >&2
    if [ ! -L "$HOME/.codex" ] && [ -d "$HOME/.codex" ]; then
      if cp -an "$HOME/.codex/." "$CLAUDE_SHARED/codex/" 2>/dev/null \
         || [ -z "$(ls -A "$HOME/.codex" 2>/dev/null)" ]; then
        rm -rf "$HOME/.codex" \
          || echo "WARN: could not remove migrated ~/.codex; continuing" >&2
      else
        echo "WARN: could not migrate ~/.codex into $CLAUDE_SHARED/codex; leaving original in place" >&2
      fi
    fi
    ln -sfn "$CLAUDE_SHARED/codex" "$HOME/.codex" \
      || echo "WARN: could not symlink ~/.codex; continuing" >&2

  EOT

  env = {
    GIT_AUTHOR_NAME     = coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)
    GIT_AUTHOR_EMAIL    = "${data.coder_workspace_owner.me.email}"
    GIT_COMMITTER_NAME  = coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)
    GIT_COMMITTER_EMAIL = "${data.coder_workspace_owner.me.email}"

    # Real (symlink-free) Claude config dir — see the CLAUDE_CONFIG_DIR block
    # in startup_script. Makes GSD updates work and is honored by Claude Code.
    CLAUDE_CONFIG_DIR = "/home/coder/.claude-shared/dot-claude"

    # Physical (symlink-free) shared Codex config root — same rationale as
    # CLAUDE_CONFIG_DIR: Codex honors CODEX_HOME as its config root, and GSD's
    # runtime shim probes $CODEX_HOME before falling back to ~/.codex.
    CODEX_HOME = "/home/coder/.claude-shared/codex"

    # uv install dirs are set system-wide in /etc/profile.d/10-uv.sh for login
    # shells. Export the same vars here for non-login-shell parity (agent shell,
    # coder_script, etc.) — same rationale as toolchain homes in the java-fullstack template.
    UV_PYTHON_INSTALL_DIR = "/opt/uv-python"
    UV_TOOL_DIR           = "/opt/uv-tools"
    UV_TOOL_BIN_DIR       = "/usr/local/bin"
  }

  metadata {
    display_name = "CPU Usage"
    key          = "0_cpu_usage"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "RAM Usage"
    key          = "1_ram_usage"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Disk"
    key          = "3_home_disk"
    script       = "coder stat disk --path $${HOME}"
    interval     = 60
    timeout      = 1
  }
}

# ── WIP auto-save (quick 261220-a1u) ──────────────────────────────────────────
# Runs wip-autosave.sh (a byte-identical copy of the canonical
# scripts/wip-autosave.sh in the public repo; refresh with cp) every 8 hours
# (6-field cron, agent-local time = UTC) and when the agent shuts down. It
# force-pushes a snapshot of uncommitted/unpushed work of each Git repo under ~
# to refs/wip/<owner>/<workspace>/<branch> and always exits 0. The stop run
# needs docker_container.workspace.destroy_grace_seconds: without it the docker
# provider stops the container with a 0s timeout and the run is killed.
resource "coder_script" "wip_autosave" {
  count        = data.coder_parameter.wip_autosave.value == "true" ? 1 : 0
  agent_id     = coder_agent.main.id
  display_name = "WIP auto-save"
  icon         = "/icon/git.svg"
  script       = file("${path.module}/wip-autosave.sh")
  cron         = "0 0 */8 * * *"
  run_on_stop  = true
  timeout      = 600
}

# ── Persistent home volume ────────────────────────────────────────────────────
#
# docker_volume has NO count — the volume must survive workspace stop/start.
# Name uses the workspace ID (UUID, immutable) — NOT the name, which can change
# and would orphan the volume. (Pitfall 2)

resource "docker_volume" "home_volume" {
  name = "coder-${data.coder_workspace.me.id}-home"

  lifecycle {
    ignore_changes = [name]
  }

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

# ── Claude config volume (per-owner) ──────────────────────────────────────────
#
# Intentionally NOT a docker_volume resource — it is referenced by name only in
# the docker_container mount below (local.claude_volume_name). A managed resource
# would be destroyed on `coder delete`, taking the owner's shared auth with it;
# prevent_destroy would instead make delete fail outright. An unmanaged, named
# Docker volume is the correct model — Docker creates it on demand and never
# auto-removes it. Discover per-owner volumes by name pattern:
#   docker volume ls --format '{{.Name}}' | grep -- '-claude$'

# ── Workspace image (built in-template) ───────────────────────────────────────
#
# Builds the in-template Dockerfile (base image + selected CPython + dev tools +
# AI SDKs + JupyterLab + Node). The image name and triggers both include the
# python_version selection, so choosing a different version produces a distinct,
# separately-cached image and forces a rebuild. keep_locally = true keeps built
# images across workspace stops.

resource "docker_image" "main" {
  name = "coder-${data.coder_workspace.me.id}-workspace-${data.coder_parameter.python_version.value}"

  build {
    context    = path.module
    dockerfile = "Dockerfile"
    build_args = {
      BASE_IMAGE     = var.workspace_image
      PYTHON_VERSION = data.coder_parameter.python_version.value
    }
  }

  triggers = {
    dockerfile_sha1 = filesha1("${path.module}/Dockerfile")
    python_version  = data.coder_parameter.python_version.value
    # Staged by push-templates.sh at push time (gitignored copy); try() yields ""
    # when absent locally so terraform validate/fmt pass without the staged file.
    selftest_sha1 = try(filesha1("${path.module}/claude-share-selftest.sh"), "")
  }

  keep_locally = true
}

# ── Workspace container ───────────────────────────────────────────────────────
#
# count = start_count — container only exists when the workspace is running.
#
# AGENT CONNECTIVITY (D-09): when CODER_ACCESS_URL=http://127.0.0.1:7080 (local
# quickstart), the init_script contains 127.0.0.1, which inside the container is
# the container loopback. The entrypoint rewrites it to host.docker.internal,
# resolved by the host entry below. For a real CODER_ACCESS_URL the replace() is
# a no-op and the host entry is benign. (Pitfall 3 / D-10)

resource "docker_container" "workspace" {
  count    = data.coder_workspace.me.start_count
  image    = docker_image.main.image_id
  name     = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
  hostname = data.coder_workspace.me.name

  # Give the agent time to run its run_on_stop coder_scripts (WIP auto-save)
  # before the container is killed. Unset, the docker provider stops the
  # container with a 0s timeout (quick 261220-a1u).
  destroy_grace_seconds = 120

  entrypoint = ["sh", "-c", replace(
    coder_agent.main.init_script,
    "/(https?://)(localhost|127\\.0\\.0\\.1)/",
    "$${1}host.docker.internal"
  )]
  env = ["CODER_AGENT_TOKEN=${coder_agent.main.token}"]

  host {
    host = "host.docker.internal"
    ip   = "host-gateway"
  }

  # Persistent home volume at /home/coder.
  volumes {
    container_path = "/home/coder"
    volume_name    = docker_volume.home_volume.name
    read_only      = false
  }

  # Per-owner Claude config volume at a neutral path. Declared AFTER /home/coder
  # so the parent mount registers first (Linux mount-namespace shadowing).
  volumes {
    container_path = "/home/coder/.claude-shared"
    volume_name    = local.claude_volume_name
    read_only      = false
  }

  # Host Docker socket — docker-outside-of-docker. The Docker CLI + Compose
  # plugin baked into the image (Dockerfile) drive the HOST daemon via this
  # socket. Compose stacks run as SIBLING containers alongside the workspace.
  # host_path is a HOST filesystem path (/var/run/docker.sock must exist on
  # the host — the Coder server's own compose.yaml already mounts it there).
  volumes {
    host_path      = "/var/run/docker.sock"
    container_path = "/var/run/docker.sock"
    read_only      = false
  }

  # Join the host docker group so the coder user can access the mounted socket.
  # Discover the correct GID with: stat -c '%g' /var/run/docker.sock on the host.
  # A mismatch between this GID and the host socket's actual GID causes
  # "permission denied" when running docker commands inside the workspace.
  # Override the docker_group_id variable if your host differs from the default.
  group_add = [var.docker_group_id]

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name"
    value = data.coder_workspace.me.name
  }
}

# ── Editor modules ────────────────────────────────────────────────────────────
#
# count = start_count mirrors docker_container. folder points at the cloned repo
# when git_repo was supplied (local.project_folder), else /home/coder.

# Browser VS Code via code-server — pre-installs Anthropic.claude-code extension via extensions argument
module "code-server" {
  count        = data.coder_workspace.me.start_count
  source       = "registry.coder.com/coder/code-server/coder"
  version      = "1.6.0"
  agent_id     = coder_agent.main.id
  folder       = local.project_folder
  display_name = "VS Code"
  extensions   = ["Anthropic.claude-code"]
  order        = 1
}

# VS Code Desktop — opens the user's locally-installed VS Code over SSH.
# [LIVE-VERIFY] Confirm the module exists at registry.coder.com/coder/vscode-desktop/coder,
# verify the exact latest version (1.3.1 is last-known-good), and confirm the
# `folder` variable is accepted — bump the pin if the registry has a newer version.
module "vscode-desktop" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/vscode-desktop/coder"
  version  = "1.3.1" # [LIVE-VERIFY] confirm version at push time
  agent_id = coder_agent.main.id
  folder   = local.project_folder
  order    = 2
}

# JetBrains Gateway — PyCharm Professional (the natural Python + AI IDE).
# folder must be an absolute path — relative paths fail module validation.
module "jetbrains-gateway" {
  count          = data.coder_workspace.me.start_count
  source         = "registry.coder.com/coder/jetbrains-gateway/coder"
  version        = "1.2.6"
  agent_id       = coder_agent.main.id
  agent_name     = "main"
  folder         = local.project_folder
  jetbrains_ides = ["PY"]
  default        = "PY"
  order          = 3
}

# JupyterLab — PRIMARY path: registry module.
# [LIVE-VERIFY] Confirm the module exists at registry.coder.com/coder/jupyterlab/coder,
# verify the exact latest version (1.3.2 is last-known-good), and confirm the
# variable names (agent_id, order) at push time. Bump pin if registry has newer.
# FALLBACK (if the module is confirmed nonexistent live): comment this module block
# and uncomment the coder_app + startup_script launch block below.
module "jupyterlab" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/jupyterlab/coder"
  version  = "1.3.2" # [LIVE-VERIFY] confirm version at push time
  agent_id = coder_agent.main.id
  order    = 4
}

# FALLBACK JupyterLab coder_app — only activate if the registry module above is
# confirmed nonexistent at push time. Comment the module block above and uncomment
# this section. The startup launch command must be added to startup_script too.
#
# resource "coder_app" "jupyterlab" {
#   count        = data.coder_workspace.me.start_count
#   agent_id     = coder_agent.main.id
#   slug         = "jupyterlab"
#   display_name = "JupyterLab"
#   url          = "http://localhost:8888"
#   icon         = "/icon/jupyter.svg"
#   subdomain    = false
#   share        = "owner"
#   order        = 4
# }
#
# Add to startup_script (idempotent, WR-03 non-fatal, backgrounded):
#   if command -v jupyter >/dev/null 2>&1; then
#     if ! ss -tlnp 2>/dev/null | grep -q ':8888 '; then
#       nohup jupyter lab \
#         --no-browser \
#         --ip=127.0.0.1 \
#         --port=8888 \
#         --NotebookApp.token='' \
#         --NotebookApp.password='' \
#         > /tmp/jupyterlab.log 2>&1 &
#     fi
#   else
#     echo "WARN: jupyter not found; skipping JupyterLab launch" >&2
#   fi

# Claude Code CLI — installs latest CLI and wires ANTHROPIC_API_KEY. CLI version
# intentionally unpinned (the Claude CLI moves fast; latest-on-start is wanted).
# The module (v5.5.3) does not take agent_name/folder/order.
# pre_install_script = local.claude_pre_install_gate (see the locals block)
# holds the module's installer until the startup_script has symlinked ~/.claude
# onto the shared volume; without it the installer raced the shared-volume
# migration on fresh workspaces and lost its download (quick 261219-p0b).
module "claude-code" {
  count               = data.coder_workspace.me.start_count
  source              = "registry.coder.com/coder/claude-code/coder"
  version             = "5.5.3"
  agent_id            = coder_agent.main.id
  anthropic_api_key   = var.anthropic_api_key
  install_claude_code = true
  pre_install_script  = local.claude_pre_install_gate
  post_install_script = local.claude_post_install_bbj_plugin
}

# ── Self-Test app ─────────────────────────────────────────────────────────────
# Command-type coder_app (has `command`, no `url`): the button opens a web
# terminal running the shared-Claude self-test baked into the image at
# /usr/local/bin/claude-share-selftest (staged into the build context by
# scripts/push-templates.sh). Exit 0 = all checks passed. No healthcheck — that
# is a url-app-only feature.
resource "coder_app" "self_test" {
  count        = data.coder_workspace.me.start_count
  agent_id     = coder_agent.main.id
  slug         = "self-test"
  display_name = "Self-Test"
  command      = "/usr/local/bin/claude-share-selftest all"
  icon         = "/icon/terminal.svg"
  share        = "owner"
  order        = 5
}
