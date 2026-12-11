# templates/vk-agent/main.tf
# Headless workspace for the Vikunja agent pipeline (vikunja-deployment: docs/agent-workflow.md, contract v1,
# and docs/coder-handover.md). The dispatcher creates one workspace per card (`prod-vk-<card>`), starts
# /usr/local/bin/vk-agent in it over `coder ssh`, and deletes it later. Nobody works in it interactively.
#
# Differences from java-fullstack, all required by the handover:
#   - NO Docker socket: a model that reaches the host daemon reaches everything on the host.
#   - NO shared per-owner Claude volume, no forced bypassPermissions, no MCP/GSD setup: the model runs with
#     its own empty config as the separate Unix user vk-model.
#   - NO git_repo parameter and no parameters at all: the wrapper clones the repository itself, and the
#     dispatcher creates workspaces with --use-parameter-defaults.
#   - A PRE-BUILT image (variable agent_image, from scripts/build-vk-agent-image.sh): no build at create.
#   - A memory limit on the container (no extra swap).
#   - The container sits on the Docker network vk-agent (172.30.99.0/24, inter-container traffic off). The
#     host firewall lets that subnet reach only port 443 on the gateway, where the edge Caddy serves the
#     plain Coder name to it (/opt/edge/sites/coder3.caddy). That is how the workspace agent connects.
#
# Claude login: the sensitive variable claude_code_oauth_token (from `claude setup-token`) reaches the
# workspace agent's environment as VK_CLAUDE_CODE_OAUTH_TOKEN. The wrapper passes it to the model process
# only, as CLAUDE_CODE_OAUTH_TOKEN. (--bare cannot be used with it: --bare reads only ANTHROPIC_API_KEY.)

terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.18"
    }
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 4.4"
    }
  }
  required_version = ">= 1.9"
}

# ── Variables (set at template push; none are workspace parameters) ───────────

variable "agent_image" {
  description = "The pre-built workspace image: the image ID that scripts/build-vk-agent-image.sh prints (sha256:...). The tag vk-agent-workspace:current is only a fallback."
  type        = string
  default     = "vk-agent-workspace:current"
}

variable "claude_code_oauth_token" {
  description = "Long-lived Claude login for the model (claude setup-token). Reaches the model process only."
  type        = string
  sensitive   = true
  default     = ""
}

variable "memory_mb" {
  description = "Memory limit of the workspace container in MiB (no extra swap)."
  type        = number
  default     = 8192
}

variable "agent_network" {
  description = "Docker network for agent workspaces (created on the host: docker network create vk-agent ...)."
  type        = string
  default     = "vk-agent"
}

variable "coder_host" {
  description = "Host name of CODER_ACCESS_URL."
  type        = string
  default     = "coder3.skillspilot.cloud"
}

variable "coder_host_ip" {
  description = "Address the workspace uses for coder_host: the vk-agent network's gateway, where the edge Caddy answers."
  type        = string
  default     = "172.30.99.1"
}

# ── Data sources ──────────────────────────────────────────────────────────────

data "coder_provisioner" "me" {}
data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# ── Workspace agent ───────────────────────────────────────────────────────────

resource "coder_agent" "main" {
  arch = data.coder_provisioner.me.arch
  os   = "linux"

  startup_script = <<-EOT
    set -e
    # Seed the home volume from /etc/skel on the very first start (idempotent).
    if [ ! -f ~/.init_done ]; then
      cp -rT /etc/skel ~
      touch ~/.init_done
    fi
  EOT

  env = {
    # Read by the vk-agent wrapper and handed to the model process only (never logged, never in a file).
    VK_CLAUDE_CODE_OAUTH_TOKEN = var.claude_code_oauth_token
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

# ── Persistent home volume ────────────────────────────────────────────────────
# Keeps the checkout and the logs (vk-agent-<card>.log) while a card waits in Needs clarification.
# Deleted with the workspace.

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

# ── Workspace container ───────────────────────────────────────────────────────

resource "docker_container" "workspace" {
  count    = data.coder_workspace.me.start_count
  image    = var.agent_image
  name     = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
  hostname = data.coder_workspace.me.name

  entrypoint = ["sh", "-c", coder_agent.main.init_script]
  env        = ["CODER_AGENT_TOKEN=${coder_agent.main.token}"]

  # The Coder name resolves to the vk-agent gateway (edge Caddy), not to the tailnet address.
  host {
    host = var.coder_host
    ip   = var.coder_host_ip
  }

  networks_advanced {
    name = var.agent_network
  }

  memory      = var.memory_mb
  memory_swap = var.memory_mb

  volumes {
    container_path = "/home/coder"
    volume_name    = docker_volume.home_volume.name
    read_only      = false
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
    label = "coder.workspace_name"
    value = data.coder_workspace.me.name
  }
  labels {
    label = "vk-agent"
    value = "true"
  }
}
