# templates/bbj-services/main.tf
# BBjServices workspace template — a daily-driver for BBj developers that
# combines a full dev environment (code-server + JetBrains Gateway + Claude Code)
# with a live BBjServices instance running on port 8888.
#
# Forked from templates/java-fullstack/main.tf. BBj-specific changes:
#   - the BBj installer is chosen by VERSION + VARIANT (mutable parameters), not by jar:
#     every start resolves the NEWEST build of that version, downloads it once into a
#     shared host cache (scripts/bbj-versions.sh writes versions.json, bbj-fetch.sh
#     downloads) and rebuilds the image only when the resolved jar changed
#   - the image builds from a minimal per-jar context under the cache (Dockerfile from
#     this template, certificate.bls + playback.properties from the read-only asset
#     folder, the jar hard-linked from the cache) instead of the whole asset folder
#   - LICENSE_SERVER build-arg is injected from var.bbj_license_server
#   - JDK is chosen from a static Adoptium 21/25 picker (mutable = false)
#   - BBjServices is started by its own coder_script.bbjservices resource
#     (detached nohup, 120s readiness wait, exits clean) instead of a startup_script background job
#   - coder_app "bbjservices" exposes localhost:8888 via subdomain routing
#
# Workspace parameters (prompted in the Coder UI at create time):
#   git_repo      — optional Git URL to clone into the workspace; editors open it
#   bbj_version   — BBj version: a cloud version (rc / stable marked) or the nightly 000 (mutable)
#   bbj_variant   — BBj, BBj + Barista + Demos, or BBj + Barista + Add-ons + Demos (mutable)
#   jdk           — Adoptium JDK 21 or 25 (static picker, mutable = false)
#
# Requires:
#   - Coder server running (compose.yaml) with BBJ_ASSETS_PATH bind-mounted read-only at
#     /mnt/bbj-assets (certificate.bls + playback.properties only) and BBJ_CACHE_PATH
#     bind-mounted read-write at /mnt/bbj-cache (owned by uid 1000)
#   - the host cron job scripts/bbj-versions.sh (writes /mnt/bbj-cache/versions.json) and
#     scripts/bbj-cache-cleanup.sh (weekly cache cleanup); see the README
#   - CODER_ACCESS_URL set to a reachable address
#   - CODER_WILDCARD_ACCESS_URL set for subdomain app routing (see FLAG-01 in README)
#   - scripts/push-templates.sh pushes the template; it snapshots versions.json into
#     bbj-versions.json (the version dropdown is built from that push-time snapshot)
#
# Resources:
#   coder_agent             — workspace agent (always present; no count)
#   coder_script            — BBjServices launch (detached nohup, 120s readiness wait, exits)
#   docker_volume           — persistent /home/coder (survives stop/start)
#   terraform_data.bbj_fetch — start only: bbj-fetch.sh downloads the jar once + builds the context
#   docker_image            — workspace image (built from the per-jar context in the cache)
#   terraform_data.bbj_pin  — start only: records the jar of the built image (stop reuses it)
#   docker_container        — ephemeral workspace container (count = start_count)
#   coder_metadata          — resolved BBj version, variant, build, date, source
#   module code-server        — browser VS Code (Claude Code extension pre-installed)
#   module jetbrains-gateway  — IntelliJ IDEA (Gateway)
#   module claude-code        — Claude Code CLI + auth wiring
#   coder_app bbjservices     — BBjServices HTTP interface on port 8888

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
    external = {
      source  = "hashicorp/external"
      version = "~> 2.3"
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

# Workspace BASE image — pinned default, overridable. Passed as the BASE_IMAGE
# build arg to the Dockerfile, which layers the JDK, Maven and Node.js on top.
variable "workspace_image" {
  default     = "codercom/enterprise-base:ubuntu"
  description = "Base image for the workspace (FROM in the Dockerfile). JDK + Maven + Node.js are layered on top."
  type        = string
}

variable "anthropic_api_key" {
  description = "Anthropic API key for Claude Code (from console.anthropic.com). Leave empty to use interactive OAuth/subscription login."
  type        = string
  sensitive   = true
  default     = ""
}

# Pinned Apache Maven version. archive.apache.org retains all releases, so the
# pin is always resolvable (unlike the dlcdn mirror, which keeps only current).
variable "maven_version" {
  description = "Apache Maven version to install (3.9.x stable line)."
  type        = string
  default     = "3.9.16"
}

# BBj license assets — the host folder bind-mounted READ-ONLY into the coder service at
# /mnt/bbj-assets. It holds only certificate.bls and playback.properties; bbj-fetch.sh
# copies both into the per-jar build context. The Dockerfile comes from this template.
variable "bbj_assets_path" {
  description = "Read-only source of certificate.bls and playback.properties: the host folder bind-mounted at /mnt/bbj-assets."
  type        = string
  default     = "/mnt/bbj-assets"
}

# BBj download cache — the host folder bind-mounted READ-WRITE into the coder service at
# /mnt/bbj-cache (owned by uid 1000). Holds versions.json (written by the host job
# scripts/bbj-versions.sh), the cached installer jars, the per-jar build contexts and the
# per-workspace pins (see templates/bbj-services/bbj-fetch.sh for the layout).
variable "bbj_cache_path" {
  description = "Read-write BBj download cache (versions.json, jars, build contexts, pins): the host folder bind-mounted at /mnt/bbj-cache."
  type        = string
  default     = "/mnt/bbj-cache"
}

# Oldest BBj version offered in the bbj_version dropdown (NN.NN form). The nightly build
# (000) is always offered. The filter itself is applied at push time: scripts/push-templates.sh
# writes the finished option list into bbj-versions.json from BBJ_MIN_VERSION (default 24.00)
# and also passes it here, where it is only validated.
variable "bbj_min_version" {
  description = "Oldest BBj version offered in the version dropdown, NN.NN form (e.g. 24.00). The nightly build (000) is always offered."
  type        = string
  default     = "24.00"

  validation {
    condition     = can(regex("^[0-9]{2}\\.[0-9]{2}$", var.bbj_min_version))
    error_message = "bbj_min_version must have the form NN.NN, for example 24.00."
  }
}

# BLS license server host:port — passed as the LICENSE_SERVER Docker build-arg
# and sed'd into playback.properties at image build time, replacing
# LICENSE_SERVER_PLACEHOLDER. Example: bls.example.com:27000
variable "bbj_license_server" {
  description = "BLS license server host:port (e.g. bls.example.com:27000). Passed as the LICENSE_SERVER Docker build-arg; must be reachable from the Docker host at image build time."
  type        = string
  default     = ""
}

# BBj ships only x86-64 Linux native libraries (libNativeUtil / libUser, and an
# x86-64 ELF loader). On arm64 hosts (Apple Silicon) an arm64 image fails at
# runtime with UnsatisfiedLinkError and "failed to open /lib64/ld-linux-x86-64.so.2".
# Pin the image to linux/amd64 so it is native on x86-64 servers and Rosetta/qemu-
# emulated on Apple Silicon. Override only if BASIS ships arm64 Linux natives.
variable "bbj_platform" {
  description = "Docker platform for the BBjServices image. BBj has no arm64 Linux build, so this must be linux/amd64 (emulated on Apple Silicon)."
  type        = string
  default     = "linux/amd64"
}

# coder_app routing mode for BBjServices. The Coder app tunnels through the agent
# (NO host port), so it is per-workspace and never conflicts — the right way to
# reach 8888 when several workspaces share a Docker host.
#   true (default)  → wildcard SUBDOMAIN routing — the deployment standard: BBj's
#                     Jetty redirects with absolute paths (e.g. / → /index.html),
#                     which escape a path prefix and 404 on the Coder dashboard.
#                     REQUIRES CODER_WILDCARD_ACCESS_URL on the server (see
#                     FLAG-01 / the nip.io tip in the README).
#   false           → PATH-based routing (…/@user/workspace/apps/bbjservices/).
#                     No wildcard URL needed, but only suitable for path-friendly
#                     apps — NOT the BBjServices web UI (absolute redirects).
variable "bbj_app_subdomain" {
  description = "coder_app routing: true = wildcard subdomain (deployment standard; requires CODER_WILDCARD_ACCESS_URL); false = path-based (breaks on BBj's absolute-path redirects)."
  type        = bool
  default     = true
}

# OPTIONAL direct host publish of container 8888 → http://<docker-host>:<port>.
# Default 0 (OFF): the coder_app above is the primary, conflict-free route. Enable
# this only for direct http://localhost:<port> access, and only when you can accept
# the caveat below.
#
# CAVEAT: a host port can be bound by only ONE container, so a fixed value collides
# when multiple BBj workspaces share a host. If you enable it, give each concurrent
# workspace a DISTINCT port (set per template version / via --variable), or leave it
# 0 and use the per-workspace coder_app route instead.
variable "bbj_host_port" {
  description = "Optional host port to publish BBjServices (container 8888) on. 0 = disabled (default; use the coder_app route). A fixed value collides across concurrent workspaces on the same host."
  type        = number
  default     = 0
}

# Bind address for the published host port. 127.0.0.1 = reachable only from the
# Docker host itself (safe default for local dev); 0.0.0.0 = reachable from other
# machines that can reach the host (use deliberately).
variable "bbj_host_port_bind" {
  description = "IP to bind the published BBjServices host port to. 127.0.0.1 (local only) or 0.0.0.0 (all interfaces)."
  type        = string
  default     = "127.0.0.1"
}

# Escape hatch for the case-insensitive project filesystem (see the
# case_insensitive_project parameter). Attaching a loopback device with
# `mount -o loop` requires the /dev/loop* device nodes, which the SYS_ADMIN
# capability alone does NOT provide inside a container — on most Docker hosts the
# loop mount fails unless the container is privileged. Set this to true to run the
# workspace container privileged WHEN (and only when) case_insensitive_project is
# also enabled; opt-out workspaces are never affected. Left false, the template
# grants only SYS_ADMIN (the narrower, preferred grant) and the loop mount may fail
# on hosts without loop-device passthrough — see README FLAG-04. This is a template
# variable (set with `--variable case_insensitive_privileged=true` at push time or a
# .tfvars), so operators need not hand-edit main.tf to fall back to privileged.
variable "case_insensitive_privileged" {
  description = "Run the workspace container privileged (only when case_insensitive_project is also enabled) so the ext4 casefold loop mount can attach a loopback device. SYS_ADMIN alone is often insufficient for loop mounts. Default false = SYS_ADMIN only. See README FLAG-04."
  type        = bool
  default     = false
}

# ── Workspace parameters (prompted at create time) ────────────────────────────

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
# home. mutable = false: this is a create-time decision (clone-once).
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

# BBj version — MUTABLE: a restart picks up the newest build of the chosen version, and a
# different version takes effect on the next start (the image is rebuilt only when the
# resolved jar differs). The options come from the PUSH-TIME snapshot bbj-versions.json
# (written by scripts/push-templates.sh from the host's versions.json): Coder >=2.25
# evaluates this form with the dynamic-parameters preview engine, which reads only the
# PUSHED TEMPLATE FILES — it cannot read the provisioner's /mnt/bbj-cache — so the list of
# versions is as fresh as the last push (a newly branched version appears after a re-push).
# The jar resolution at build time reads the LIVE /mnt/bbj-cache/versions.json instead, so
# new builds of an existing version are picked up without a push (see local.bbj_jar).
# No snapshot (never pushed with a populated cache) = no options = a free-text box that
# still goes through the same jar lookup.
data "coder_parameter" "bbj_version" {
  name         = "bbj_version"
  display_name = "BBj version"
  description  = "BBj version to run. Each start uses the newest build of the chosen version: a version that is still moving (the release candidate, the nightly build) is re-downloaded and the image rebuilt when a new build appeared; a finished version is reused from the cache. A different version or variant takes effect on the next start. The list is a snapshot from the last scripts/push-templates.sh run."
  type         = "string"
  default      = local.bbj_version_default
  mutable      = true
  icon         = "/icon/java.svg"
  order        = 2

  dynamic "option" {
    for_each = local.bbj_version_options
    content {
      name  = option.value.name
      value = option.value.value
    }
  }
}

# BBj variant — MUTABLE, same semantics as the version. The BBj-only installer is the
# smallest; the Barista and demos variants add the sample applications.
data "coder_parameter" "bbj_variant" {
  name         = "bbj_variant"
  display_name = "BBj variant"
  description  = "Which BBj installer to use for the chosen version. Takes effect on the next start (the image is rebuilt when the resolved installer changes)."
  type         = "string"
  default      = "BBjBaristaDemos"
  mutable      = true
  icon         = "/icon/java.svg"
  order        = 3

  option {
    name  = "BBj only"
    value = "BBj"
  }
  option {
    name  = "BBj + Barista + Demos"
    value = "BBjBaristaDemos"
  }
  option {
    name  = "BBj + Barista + Add-ons + Demos"
    value = "BBjBaristaAddonDemos"
  }
}

# JDK selection — Adoptium 21 or 25 only (the BBj Dockerfiles hard-fail on any
# non-Adoptium JDK). Build-time, mutable = false: a different JDK is a new
# workspace (the image must be rebuilt with the new JDK build-arg). Default is
# adoptium-25, matching the production-standard BBj 26.01 pairing.
data "coder_parameter" "jdk" {
  name         = "jdk"
  display_name = "JDK"
  description  = "Adoptium JDK to install. Build-time selection — changing it requires a new workspace. The BBj Dockerfiles hard-fail on non-Adoptium JDKs; only Adoptium 21 and 25 are offered."
  type         = "string"
  default      = "adoptium-25"
  mutable      = false
  icon         = "/icon/java.svg"
  order        = 4

  option {
    name  = "Adoptium (Temurin) JDK 21 — LTS"
    value = "adoptium-21"
  }
  option {
    name  = "Adoptium (Temurin) JDK 25 — LTS"
    value = "adoptium-25"
  }
}

# Optional ext4 casefold loopback image — create-time opt-in for case-insensitive
# project folder. Default OFF (false): a workspace that does not set this parameter
# is byte-for-byte identical to the baseline (no capabilities block, no casefold
# block runs). mutable = false: the filesystem type is a create-time decision;
# changing it after clone would corrupt the mount chain.
data "coder_parameter" "case_insensitive_project" {
  name         = "case_insensitive_project"
  display_name = "Case-insensitive project folder"
  description  = "When enabled, the project folder is backed by an ext4 casefold loopback image, making file-name lookups case-insensitive (e.g. Foo.bbj and foo.bbj resolve to the same file). Intended for CarIT and other Windows-origin codebases that assume a case-insensitive filesystem. Create-time only (mutable = false) — a different setting requires a new workspace."
  type         = "bool"
  default      = "false"
  mutable      = false
  icon         = "/icon/folder.svg"
  order        = 5
}

# Size of the casefold loopback image in gigabytes. Only used when
# case_insensitive_project = true. The image is sparse (truncate -s), so it
# consumes real space only as data is written — the number here is a ceiling,
# not an upfront allocation. mutable = false: resizing the image on an existing
# workspace would require unmounting, resize2fs, and re-mounting — out of scope
# for the startup_script; a new workspace is the upgrade path.
data "coder_parameter" "case_insensitive_size_gb" {
  name         = "case_insensitive_size_gb"
  display_name = "Case-insensitive image size (GB)"
  description  = "Size of the sparse ext4 casefold loopback image in gigabytes. Only relevant when 'Case-insensitive project folder' is enabled. The image is sparse (truncate -s), so this is a ceiling, not an upfront allocation. Default 20 GB is sufficient for most codebases."
  type         = "number"
  default      = "20"
  mutable      = false
  icon         = "/icon/folder.svg"
  order        = 6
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
  # auto-removes it, so it survives workspace deletion.
  claude_volume_name = "coder-${data.coder_workspace_owner.me.id}-claude"

  # Project folder derivation from the optional git_repo parameter.
  repo_url       = data.coder_parameter.git_repo.value
  repo_name      = local.repo_url != "" ? replace(basename(local.repo_url), ".git", "") : ""
  project_folder = local.repo_name != "" ? "/home/coder/${local.repo_name}" : "/home/coder"

  # ── BBj version list (push-time snapshot) ────────────────────────────────
  # bbj_versions snapshot = bbj-versions.json inside the TEMPLATE FILES, written by
  # scripts/push-templates.sh (a copy of the host's versions.json). The dynamic-
  # parameters preview engine that renders the creation form reads only pushed template
  # files, never /mnt, so the dropdown can only be as fresh as the last push. Missing
  # snapshot -> {} -> an empty option list -> the parameter degrades to free text.
  bbj_snapshot = try(jsondecode(file("${path.module}/bbj-versions.json")), {})

  # The live file, read at plan time on the provisioner (which has the cache mounted). On a
  # start the path comes from data.external.bbj_index, which first refreshes the file when
  # it is older than 5 minutes; referencing its result makes file() wait for the refresh.
  bbj_index_status = try(data.external.bbj_index[0].result.status, "skipped")
  bbj_index_age    = try(data.external.bbj_index[0].result.age, "")
  bbj_live_path    = try(data.external.bbj_index[0].result.path, "${var.bbj_cache_path}/versions.json")
  bbj_live         = try(jsondecode(file(local.bbj_live_path)), {})

  # The dropdown is precomputed by scripts/push-templates.sh into the snapshot: "options"
  # (newest first, filtered by bbj_min_version / BBJ_MIN_VERSION, nightly 000 last, with
  # labels) and "default" (the stable version). Computing it here with tonumber/regex/sort
  # worked in terraform but not in the form's dynamic-parameters preview engine, which
  # then offered only 000.
  bbj_version_options = try(local.bbj_snapshot.options, [])
  bbj_version_default = try(local.bbj_snapshot.default, "000")

  # rc = highest real version, stable = second highest (computed by bbj-versions.sh).
  bbj_snap_rc     = try(local.bbj_snapshot.rc, "")
  bbj_snap_stable = try(local.bbj_snapshot.stable, "")

  # ── BBj jar resolution (per start; stop reuses the pin) ───────────────────
  # CH-2: for the chosen version + variant the jar is the NEWEST build of that version, so
  # a moving version (nightly, release candidate) yields a new jar NAME over time, and the
  # jar name is the image rebuild trigger. Sources, in order, on a START:
  #   1. live      /mnt/bbj-cache/versions.json (always current; the preview engine cannot
  #                read it, the provisioner can)
  #   2. pin       the jar of the image last built for THIS workspace, when it belongs to
  #                the same version and variant (the "_" keeps BBj from matching
  #                BBjBaristaDemos)
  #   3. snapshot  the push-time snapshot
  # On a STOP (or delete) the pin wins: docker_image has no count, so every stop build
  # re-plans it. Re-resolving from the live file there would turn a new nightly build into
  # a 1.5 GB download plus image build in the middle of the autostop. The pin is written
  # after each successful build by terraform_data.bbj_pin. Residual risk: a stop with a
  # missing pin AND a moved version fails (the build context is missing); the next start
  # recovers.
  bbj_ver = data.coder_parameter.bbj_version.value
  bbj_var = data.coder_parameter.bbj_variant.value

  jar_live     = try(local.bbj_live.versions[local.bbj_ver][local.bbj_var].jar, "")
  jar_snapshot = try(local.bbj_snapshot.versions[local.bbj_ver][local.bbj_var].jar, "")
  jar_pinned   = try(trimspace(file("${var.bbj_cache_path}/pins/${data.coder_workspace.me.id}")), "")
  pin_matches  = startswith(local.jar_pinned, "${local.bbj_var}${local.bbj_ver}_")

  jar_start = (
    local.jar_live != "" ? local.jar_live :
    local.pin_matches ? local.jar_pinned :
    local.jar_snapshot
  )
  jar_start_source = (
    local.jar_live != "" ? "live" :
    local.pin_matches ? "pin" :
    local.jar_snapshot != "" ? "snapshot" : "none"
  )

  bbj_on_start = data.coder_workspace.me.start_count == 1
  bbj_jar      = (!local.bbj_on_start && local.jar_pinned != "") ? local.jar_pinned : local.jar_start
  bbj_jar_source = (
    (!local.bbj_on_start && local.jar_pinned != "") ? "pin" : local.jar_start_source
  )

  bbj_dockerfile_sha1 = filesha1("${path.module}/Dockerfile")

  # Per-jar build context inside the cache: bbj-fetch.sh fills it with exactly the
  # Dockerfile, playback.properties, certificate.bls and the (hard-linked) jar. The
  # Dockerfile hash in the name keeps two template versions from racing on one
  # shared Dockerfile. kreuzwerker/docker 4.7.0 does not touch build.context at plan
  # time (it is opened in Create only), so the directory may be created by the
  # fetch step at apply time.
  bbj_ctx_dir = "${var.bbj_cache_path}/ctx/${trimsuffix(local.bbj_jar, ".jar")}-${substr(local.bbj_dockerfile_sha1, 0, 12)}"

  # A docker-tag-safe slug derived from the resolved jar filename and JDK gives each
  # jar/JDK pairing a distinct image name and rebuild trigger.
  bbj_slug = "${lower(replace(replace(local.bbj_jar, ".jar", ""), "/[^a-zA-Z0-9_.-]/", "-"))}-${data.coder_parameter.jdk.value}"

  # Metadata for the workspace page (coder_metadata.bbj).
  bbj_rc_now     = try(local.bbj_live.rc, local.bbj_snap_rc)
  bbj_stable_now = try(local.bbj_live.stable, local.bbj_snap_stable)
  bbj_label = (
    local.bbj_ver == "000" ? "Nightly trunk build (000)" :
    "${substr(local.bbj_ver, 0, 2)}.${substr(local.bbj_ver, 2, 2)}${local.bbj_ver == local.bbj_rc_now ? " (release candidate)" : (local.bbj_ver == local.bbj_stable_now ? " (stable)" : "")}"
  )
  bbj_jar_stamp = try(regex("_([0-9]{2})-([0-9]{2})-([0-9]{4})_([0-9]{2})([0-9]{2})\\.jar$", local.bbj_jar), null)
  bbj_built = (
    (local.jar_live != "" && local.bbj_jar == local.jar_live) ?
    try(local.bbj_live.versions[local.bbj_ver][local.bbj_var].built, "unknown") :
    try(format("%s-%s-%s %s:%s", local.bbj_jar_stamp[2], local.bbj_jar_stamp[0], local.bbj_jar_stamp[1], local.bbj_jar_stamp[3], local.bbj_jar_stamp[4]), "unknown")
  )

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
    # bbj-local: BBjServices' own bbj-ls MCP endpoint (127.0.0.1:5009, BBj 26.03+) for
    # bbj_check_syntax/bbj_format/bbj_denum against this installation. Only this
    # container runs BBjServices, so it is enabled through a container-local managed-
    # settings drop-in (/etc is not on the shared volume) — never in the shared user
    # settings, which would enable it in every workspace of the owner. Managed
    # enabledPlugins also installs the plugin on the next Claude Code session start.
    if sudo mkdir -p /etc/claude-code/managed-settings.d \
       && printf '%s\n' '{ "enabledPlugins": { "bbj-local@basis-bbj": true } }' \
          | sudo tee /etc/claude-code/managed-settings.d/50-bbj-local.json >/dev/null; then
      echo "bbj-local enabled for this container (managed settings drop-in)."
    else
      echo "WARN: could not write the bbj-local managed-settings drop-in; continuing" >&2
    fi
    exit 0
  EOT
}

# ── Workspace agent ───────────────────────────────────────────────────────────
#
# coder_agent has NO count — it must always exist so the token and init_script
# are generated even when the workspace is stopped.

resource "coder_agent" "main" {
  arch = data.coder_provisioner.me.arch
  os   = "linux"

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
    # top-level "mcpServers" key of the shared ~/.claude.json. Idempotent and
    # non-fatal under set -e (WR-03 warn-and-continue).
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
    # Idempotent (skip if already installed) and non-fatal (WR-03).
    if [ ! -e "$HOME/.claude/gsd-core" ]; then
      if command -v npm >/dev/null 2>&1; then
        npx -y @opengsd/gsd-core@latest --claude --global \
          || echo "WARN: GSD install failed; continuing without it" >&2
      else
        echo "WARN: npm not found; skipping GSD install" >&2
      fi
    fi

    # ── Case-insensitive project folder (ext4 casefold loopback) ─────────────
    # MECHANISM: when case_insensitive_project=true, a sparse ext4 image file is
    # created at $HOME/.casefold/project.img on the persistent home volume and
    # loop-mounted at the project folder BEFORE the git clone below. From inside
    # the mount, filename lookups are case-insensitive via the kernel-native
    # ext4 casefold feature (CONFIG_UNICODE, same mechanism used by Android/Proton).
    # PURPOSE: CarIT and similar Windows-origin codebases assume a case-insensitive
    # filesystem; on a normal Linux ext4 mount Foo.bbj and foo.bbj are distinct files,
    # which breaks those projects. This block gives case-insensitive lookup without
    # FUSE or a host bind-mount.
    # SYS_ADMIN DEPENDENCY: sudo mount -o loop requires SYS_ADMIN capability.
    # The docker_container.workspace dynamic "capabilities" block in main.tf adds
    # SYS_ADMIN ONLY when this parameter is true (mirroring the dynamic "ports"
    # pattern), so non-opt-in workspaces have no additional privileges.
    # PERSISTENCE: the .img file lives on the home volume and survives stop/start.
    # The idempotent mountpoint guard (mountpoint -q) re-establishes the loop mount
    # on every start without double-mounting or losing data.
    # RUNTIME CAVEAT: whether the loop mount actually works inside a container with
    # SYS_ADMIN depends on the host kernel and provider; the documented fallback is
    # privileged = true (see the capabilities block comment in main.tf). Static
    # analysis CANNOT prove this works — see the README for the required live-deploy
    # verification steps.
    if [ "${data.coder_parameter.case_insensitive_project.value}" = "true" ]; then
      IMG="$HOME/.casefold/project.img"
      MP="${local.project_folder}"

      # GUARD: never mount over the home root. local.project_folder resolves to
      # /home/coder ONLY when no git_repo was supplied. Loop-mounting the casefold
      # image there would shadow the ENTIRE home volume — hiding ~/.claude-shared
      # (a separate nested mount), the GSD install, dotfiles, and .init_done — and
      # break the workspace. The feature is meaningful only for a project SUBDIR,
      # which is exactly what CarIT (cloned via git_repo) produces. If enabled
      # without a repo, skip with a clear message rather than corrupt the home.
      if [ "$MP" = "$HOME" ] || [ "$MP" = "/home/coder" ]; then
        echo "WARN: case_insensitive_project is enabled but no git_repo was set, so the project folder is the home root ($MP). Refusing to mount the casefold image over the entire home volume. Set a git_repo so the project folder is a subdirectory; the casefold mount will then apply to it. Skipping casefold setup." >&2
      else
        mkdir -p "$HOME/.casefold" "$MP" \
          || echo "WARN: could not create casefold dirs; continuing" >&2

        # Create the sparse image and format it only on first workspace start.
        # truncate -s creates a sparse file (no upfront allocation); mkfs.ext4 -O
        # casefold enables the kernel unicode casefold feature (requires e2fsprogs
        # >= 1.43 and CONFIG_UNICODE in the host kernel). -E encoding=utf8 selects
        # the encoding table. -F suppresses the "not a block device" warning.
        if [ ! -f "$IMG" ]; then
          truncate -s ${data.coder_parameter.case_insensitive_size_gb.value}G "$IMG" \
            || echo "WARN: truncate casefold image failed; continuing" >&2
          mkfs.ext4 -O casefold -E encoding=utf8 -F "$IMG" \
            || echo "WARN: mkfs.ext4 casefold failed; continuing" >&2
        fi

        # Loop-mount idempotently: skip if already a mountpoint (restart path).
        # CRITICAL: chown/lost+found-removal/chattr run ONLY inside the successful
        # mount branch — otherwise a failed mount would leave them operating on the
        # underlying home-volume directory (mutating real home data, not the image).
        if ! mountpoint -q "$MP"; then
          if sudo mount -o loop "$IMG" "$MP"; then
            # Fix ownership so coder can write into the mounted directory.
            sudo chown coder:coder "$MP" \
              || echo "WARN: chown casefold mountpoint failed; continuing" >&2

            # The ext4 'casefold' feature only ENABLES per-directory case folding;
            # the +F flag must still be set on an EMPTY directory. A fresh mkfs
            # leaves a lost+found entry, so the mount root is NOT empty and a naive
            # `chattr +F` on it fails. Remove lost+found first (it is only used by
            # fsck and is expendable on a loopback dev image), then flag the now-
            # empty root. The flag is stored in the on-disk inode and PERSISTS, so
            # on restarts the root is non-empty (holds the clone) and the emptiness
            # guard below correctly skips re-flagging (avoiding a spurious failure).
            if [ -d "$MP/lost+found" ]; then
              sudo rm -rf "$MP/lost+found" \
                || echo "WARN: could not remove lost+found; casefold flag may not apply; continuing" >&2
            fi
            if [ -z "$(ls -A "$MP" 2>/dev/null)" ]; then
              chattr +F "$MP" \
                || echo "WARN: chattr +F on casefold root failed (needs an empty dir + kernel CONFIG_UNICODE; fallback: flag an empty subdir and clone into it); continuing" >&2
            fi
          else
            # Mount failed — most commonly because SYS_ADMIN alone cannot set up a
            # loop device without the /dev/loop* nodes (see README FLAG-04: the
            # reliable fallback is privileged = true on the workspace container).
            echo "WARN: loop mount of casefold image failed; the project folder will remain case-SENSITIVE. SYS_ADMIN alone is often insufficient for loop mounts — set privileged = true (see README FLAG-04). Continuing." >&2
          fi
        fi
      fi
    fi

    # ── Optional project repo clone (git_repo parameter) ──────────────────────
    # Clone the user-supplied repo into the derived project folder on first start.
    # Idempotent: skip if the checkout already exists. Non-fatal (WR-03).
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

    # JDK/Maven are installed system-wide in the image at fixed paths regardless
    # of which JDK was selected. Export the homes here for parity in non-login
    # shells (login shells also get them from /etc/profile.d/10-java-maven.sh).
    JAVA_HOME  = "/opt/java/default"
    MAVEN_HOME = "/opt/maven"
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

# ── BBjServices — dedicated script (WR-03 non-fatal) ─────────────────────────
# Detached launch model: this script starts BBjServices in a background sudo
# child, waits up to 120 s for port 8888 to become active, then EXITS so the
# coder_agent lifecycle sees the script as "complete" and does NOT show the
# "workspace may be incomplete" banner in terminals.
#
# Why the explicit FD redirects matter:
#   The July "output pipes were not closed after 10s" warning happened because
#   a bare `nohup … &` child INHERITS the coder_script's stdout/stderr pipe FDs.
#   Even though the parent shell exits, those inherited FDs remain open inside
#   the background process, so the coder agent's pipe reader never reaches EOF
#   and never declares the script finished — causing the never-ending lifecycle.
#   The `</dev/null >>log 2>&1` inside the sudo child detaches ALL THREE file
#   descriptors before BBjServices starts, so the coder_script's pipes close
#   the instant this script exits. This fixes both the pipes-not-closed warning
#   AND the banner. Exit 1 on failed start is deliberate: a genuinely broken
#   BBjServices should surface as a script error in the dashboard.

resource "coder_script" "bbjservices" {
  agent_id           = coder_agent.main.id
  display_name       = "BBjServices"
  run_on_start       = true
  start_blocks_login = false

  script = <<-EOT
    #!/bin/sh
    if [ ! -x /opt/bbx/bin/bbjservices ]; then
      echo "WARN: /opt/bbx/bin/bbjservices not found; BBjServices will not be available on port 8888" >&2
      exit 0
    fi

    if ss -tlnp 2>/dev/null | grep -q ':8888'; then
      echo "BBjServices already running (port 8888 active); nothing to do."
      exit 0
    fi

    echo "Starting BBjServices (detached, as root via sudo) — launcher output goes to /tmp/bbjservices-launch.log"
    sudo sh -c 'nohup /opt/bbx/bin/bbjservices --launchd </dev/null >>/tmp/bbjservices-launch.log 2>&1 &'

    i=0
    while [ $i -lt 120 ]; do
      if ss -tlnp 2>/dev/null | grep -q ':8888'; then
        echo "BBjServices up on :8888"
        exit 0
      fi
      i=$((i + 1))
      sleep 1
    done

    echo "ERROR: BBjServices did not come up on :8888 within 120s" >&2
    tail -n 40 /tmp/bbjservices-launch.log >&2 || true
    exit 1
  EOT
}

# ── Persistent home volume ────────────────────────────────────────────────────
#
# docker_volume has NO count — the volume must survive workspace stop/start.
# Name uses the workspace ID (UUID, immutable) — NOT the name, which can change
# and would orphan the volume.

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
# would be destroyed on `coder delete`; an unmanaged, named Docker volume is the
# correct model — Docker creates it on demand and never auto-removes it.

# ── BBj jar fetch (start only) ────────────────────────────────────────────────
#
# Runs bbj-fetch.sh on the provisioner on every START (the resource is created anew per
# start because count follows start_count). On a cache hit it makes no network call and
# only refreshes the last-use markers; on a miss it downloads the resolved jar ONCE into
# the shared cache (mkdir lock, temp file + rename, size check, completion marker). Either
# way the per-jar build context exists afterwards, before docker_image needs it — also
# when the image was pruned and has to be rebuilt. A jar that cannot be resolved fails
# HERE, loudly and with the remedy, at apply time (never as a plan-time precondition, so a
# template push cannot fail on an empty cache). The jar name reaches the script only
# through the environment, never inside a command string.
# ── Builds index refresh (start only, plan time) ─────────────────────────────
#
# The hourly host cron (scripts/bbj-versions.sh) can lag up to an hour behind a new build.
# On a START this re-scrapes the builds index first when versions.json is older than
# 5 minutes (about 20 s, capped at 45 s), so the jar resolution in locals sees new builds.
# Best effort: the script always exits 0; on failure the previous versions.json is used.
# Stops and deletes (count 0) never scrape: they reuse the pin.
data "external" "bbj_index" {
  count   = data.coder_workspace.me.start_count
  program = ["/bin/sh", "${abspath(path.module)}/bbj-index-refresh.sh", var.bbj_cache_path, "300", "45"]
}

resource "terraform_data" "bbj_fetch" {
  count            = data.coder_workspace.me.start_count
  triggers_replace = [local.bbj_jar, local.bbj_ctx_dir]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "${abspath(path.module)}/bbj-fetch.sh"]
    command     = "fetch"
    environment = {
      BBJ_JAR        = local.bbj_jar
      BBJ_JAR_SOURCE = local.bbj_jar_source
      BBJ_VERSION    = local.bbj_ver
      BBJ_VARIANT    = local.bbj_var
      BBJ_CACHE_DIR  = var.bbj_cache_path
      BBJ_ASSETS_DIR = var.bbj_assets_path
      BBJ_DOCKERFILE = abspath("${path.module}/Dockerfile")
      BBJ_CTX_DIR    = local.bbj_ctx_dir
      # Logged only: result of the start-time builds index refresh.
      BBJ_INDEX_STATUS = local.bbj_index_status
      BBJ_INDEX_AGE    = local.bbj_index_age
    }
  }
}

# ── Workspace image (built from the per-jar context in the cache) ─────────────
#
# The build context is ctx/<jar-stem>-<dockerfile-sha12>/ under the cache, prepared by
# terraform_data.bbj_fetch: the template Dockerfile, playback.properties and
# certificate.bls (from the read-only asset folder) and the jar (hard link into the cache).
# /mnt/bbj-assets itself is no longer a build context. The resolved jar name (local.bbj_jar)
# is the rebuild trigger together with the Dockerfile, JDK, Maven, license server and
# platform, so a new build of a moving version rebuilds the image and an unchanged
# version never does.

resource "docker_image" "main" {
  name = "coder-${data.coder_workspace.me.id}-bbj-${local.bbj_slug}"

  build {
    context    = local.bbj_ctx_dir
    dockerfile = "Dockerfile"
    platform   = var.bbj_platform
    build_args = {
      BASE_IMAGE     = var.workspace_image
      JDK            = data.coder_parameter.jdk.value
      BBJ_JAR_NAME   = local.bbj_jar
      MAVEN_VERSION  = var.maven_version
      LICENSE_SERVER = var.bbj_license_server
    }
  }

  triggers = {
    dockerfile_sha1 = local.bbj_dockerfile_sha1
    bbj_jar         = local.bbj_jar
    slug            = local.bbj_slug
    jdk             = data.coder_parameter.jdk.value
    maven_version   = var.maven_version
    license_server  = var.bbj_license_server
    platform        = var.bbj_platform
  }

  # false: a moving version (nightly, release candidate) yields a new multi-GB image for
  # every new build; with keep_locally = true every replaced image would stay on the host
  # forever. false removes a replaced image and the image of a deleted workspace. (The
  # first replacement after this template update still keeps the old image once: the
  # destroy uses the prior state, which has keep_locally = true.)
  keep_locally = false

  depends_on = [terraform_data.bbj_fetch]
}

# ── BBj pin (start only) ──────────────────────────────────────────────────────
#
# After a successful build, record the jar of the image that was ACTUALLY built for this
# workspace. The stop and delete builds read it (local.jar_pinned) so a stop never
# re-resolves, downloads or rebuilds. Created anew on every start (count = start_count).
resource "terraform_data" "bbj_pin" {
  count            = data.coder_workspace.me.start_count
  triggers_replace = [docker_image.main.image_id, local.bbj_jar]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "${abspath(path.module)}/bbj-fetch.sh"]
    command     = "pin"
    environment = {
      BBJ_JAR          = local.bbj_jar
      BBJ_CACHE_DIR    = var.bbj_cache_path
      BBJ_WORKSPACE_ID = data.coder_workspace.me.id
    }
  }
}

# ── Workspace container ───────────────────────────────────────────────────────
#
# count = start_count — container only exists when the workspace is running.
#
# AGENT CONNECTIVITY: when CODER_ACCESS_URL=http://127.0.0.1:7080 (local
# quickstart), the init_script contains 127.0.0.1, which inside the container is
# the container loopback. The entrypoint rewrites it to host.docker.internal.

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

  # Publish BBjServices (container 8888) to a host port so it is reachable at
  # http://<docker-host>:<bbj_host_port> directly (e.g. http://localhost:8888),
  # alongside the coder_app route. Disabled when bbj_host_port = 0.
  dynamic "ports" {
    for_each = var.bbj_host_port > 0 ? [1] : []
    content {
      internal = 8888
      external = var.bbj_host_port
      ip       = var.bbj_host_port_bind
      protocol = "tcp"
    }
  }

  # Privileged escape hatch for the casefold loop mount — ON only when the
  # workspace opted into case_insensitive_project AND the operator set the
  # case_insensitive_privileged variable. Privileged exposes the host /dev
  # (including the /dev/loop* nodes that SYS_ADMIN alone does not provide), which
  # is what makes `mount -o loop` reliably succeed inside the container. For every
  # opt-out workspace this evaluates to false (the Docker default) — no behavioral
  # change. See README FLAG-04 and the case_insensitive_privileged variable.
  privileged = data.coder_parameter.case_insensitive_project.value ? var.case_insensitive_privileged : false

  # SYS_ADMIN capability for the ext4 casefold loop mount.
  # Granted ONLY when case_insensitive_project = true (mirrors the dynamic "ports"
  # pattern above). When the parameter is false (the default), this block is absent
  # and the container has NO additional privileges — non-opt-in workspaces are
  # byte-for-byte unchanged. SYS_ADMIN is the minimum capability required for
  # sudo mount -o loop (the loop mount in the casefold startup_script block).
  # This is NOT a new privilege escalation: /var/run/docker.sock is already mounted
  # below (~line 665 in the original), and a process that can write to the Docker
  # socket already has effective host-root access on this single-operator setup.
  # If loop devices are not available to SYS_ADMIN alone in this provider/kernel
  # configuration, the documented fallback is to set privileged = true on this
  # container — do NOT default to privileged; SYS_ADMIN alone is preferred.
  dynamic "capabilities" {
    for_each = data.coder_parameter.case_insensitive_project.value ? [1] : []
    content {
      add = ["SYS_ADMIN"]
    }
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

# ── BBj build metadata (workspace page) ───────────────────────────────────────
#
# Shows which BBj the running workspace was built from: the version label, variant,
# resolved jar, its build date and where the jar name was resolved from.
resource "coder_metadata" "bbj" {
  count       = data.coder_workspace.me.start_count
  resource_id = docker_container.workspace[0].id

  item {
    key   = "BBj version"
    value = local.bbj_label
  }
  item {
    key   = "BBj variant"
    value = local.bbj_var
  }
  item {
    key   = "BBj build"
    value = local.bbj_jar
  }
  item {
    key   = "Build date"
    value = local.bbj_built
  }
  item {
    key   = "Resolved from"
    value = local.bbj_jar_source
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

# JetBrains Gateway — IntelliJ IDEA only (the natural Java IDE).
# folder must be an absolute path — relative paths fail module validation.
module "jetbrains-gateway" {
  count          = data.coder_workspace.me.start_count
  source         = "registry.coder.com/coder/jetbrains-gateway/coder"
  version        = "1.2.6"
  agent_id       = coder_agent.main.id
  agent_name     = "main"
  folder         = local.project_folder
  jetbrains_ides = ["IU"]
  default        = "IU"
  order          = 2
}

# Claude Code CLI — installs latest CLI and wires ANTHROPIC_API_KEY.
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

# ── BBjServices app ──────────────────────────────────────────────────────────
#
# Exposes the BBjServices HTTP interface (port 8888) as a Coder app. Tunnels
# through the agent — no host port, so it is per-workspace and conflict-free.
# Routing mode is var.bbj_app_subdomain (default false = path-based, which needs no
# wildcard URL; true = subdomain, which requires CODER_WILDCARD_ACCESS_URL — see
# FLAG-01). share="owner" restricts access to the workspace owner (T-m12-02).
# The healthcheck polls the server root; interval=10s, threshold=6 (60s grace).

resource "coder_app" "bbjservices" {
  agent_id     = coder_agent.main.id
  slug         = "bbjservices"
  display_name = "BBjServices"
  url          = "http://localhost:8888"
  icon         = "/icon/java.svg"
  subdomain    = var.bbj_app_subdomain
  share        = "owner"

  healthcheck {
    url       = "http://localhost:8888/"
    interval  = 10
    threshold = 6
  }
}
