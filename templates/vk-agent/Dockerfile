# templates/vk-agent/Dockerfile
#
# Agent layer of the vk-agent workspace image (Vikunja agent pipeline, contract v1 in
# vikunja-deployment/docs/agent-workflow.md and docs/coder-handover.md).
#
# NOT built by the template. scripts/build-vk-agent-image.sh builds it on the Coder host in two steps:
#   1. templates/java-fullstack/Dockerfile with JDK=oracle-25 -> vk-agent-base:<tag> (the developers' toolchain:
#      Oracle JDK 25 (Oracle JDK 21 is no longer a free download), Maven, Node LTS, git, Playwright chromium)
#   2. this Dockerfile FROM that base                       -> vk-agent-workspace:<tag>
# The template then references the finished image (variable agent_image), so `coder create` never builds and
# stays far inside the dispatcher's launch_timeout_seconds.
#
# What this layer adds, and why:
#   - a pinned Claude Code, auto-updater off (the wrapper's flags are reviewed against one version);
#   - the model user vk-model (uid 1001): no sudo, no docker group, own home outside the /home/coder volume.
#     The wrapper runs as coder and starts the model as vk-model, so the model cannot read the wrapper's
#     /proc/<pid>/environ or ptrace it (contract: "Secret isolation");
#   - the group vkwork for the run and checkout directories the two users share, and acl for setfacl;
#   - /etc/vk-agent for the instruction file (root-owned, read-only for the model).
# The vk-agent wrapper (vk_agent.py) and the instruction file are installed below.

ARG BASE_IMAGE
FROM ${BASE_IMAGE}

USER root

# ── Claude Code (pinned) ─────────────────────────────────────────────────────
ARG CLAUDE_CODE_VERSION=2.1.341
ENV DISABLE_AUTOUPDATER=1
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && claude --version | grep -F "${CLAUDE_CODE_VERSION}"

# ── Playwright for the model's UI checks (pinned) ────────────────────────────
# The base image has chromium and its system libraries in /ms-playwright (PLAYWRIGHT_BROWSERS_PATH), but no
# playwright package. Install one pinned version globally, so a check script in the run directory can
# require('playwright') (the wrapper passes NODE_PATH and PLAYWRIGHT_BROWSERS_PATH to the model), and fetch the
# chromium build that this version expects into the same world-readable folder.
ARG PLAYWRIGHT_VERSION=1.66.0
RUN npm install -g "playwright@${PLAYWRIGHT_VERSION}" \
 && PLAYWRIGHT_BROWSERS_PATH=/ms-playwright playwright install chromium \
 && chmod -R o+rX /ms-playwright \
 && NODE_PATH=/usr/lib/node_modules PLAYWRIGHT_BROWSERS_PATH=/ms-playwright node -e \
    "require('playwright').chromium.launch().then(b => b.version()).then(v => { console.log('chromium', v); process.exit(0) })"

# ── acl (setfacl, for the shared run and checkout directories) ───────────────
RUN apt-get update \
 && apt-get install -y --no-install-recommends acl \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

# ── The model user and the shared group ──────────────────────────────────────
# vk-model gets no sudo and no docker group. Its home lives in the image (not on the persistent
# /home/coder volume), so its Claude config starts empty on every workspace start.
RUN set -eux; \
    groupadd --system vkwork; \
    useradd --uid 1001 --create-home --home-dir /home/vk-model --shell /bin/bash vk-model; \
    usermod -aG vkwork vk-model; \
    usermod -aG vkwork coder; \
    chmod 0700 /home/vk-model; \
    if id -nG vk-model | grep -qwE 'sudo|docker|admin'; then echo "vk-model must not be privileged" >&2; exit 1; fi; \
    if [ -e /etc/sudoers.d/vk-model ]; then exit 1; fi

# ── Instruction file location ────────────────────────────────────────────────
RUN install -d -o root -g root -m 0755 /etc/vk-agent

# ── The wrapper, its instruction file and the model's git identity ───────────
# vk_agent.py becomes /usr/local/bin/vk-agent (AGENT_CMD of the dispatcher). Root-owned, so neither user
# can change the wrapper or the rules. Optional tuning goes to /etc/vk-agent/config.json (model, max_turns,
# max_budget_usd, build_tools).
# The model's commits carry the GitHub bot account as author (its noreply address), so GitHub shows the bot.
ARG GIT_AUTHOR_NAME=skillspilot-agent
ARG GIT_AUTHOR_EMAIL=367833251+skillspilot-agent@users.noreply.github.com
COPY vk_agent.py /usr/local/bin/vk-agent
COPY instructions.md /etc/vk-agent/instructions.md
RUN set -eux; \
    chown root:root /usr/local/bin/vk-agent /etc/vk-agent/instructions.md; \
    chmod 0755 /usr/local/bin/vk-agent; \
    chmod 0644 /etc/vk-agent/instructions.md; \
    printf '[user]\n\tname = %s\n\temail = %s\n' "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" > /home/vk-model/.gitconfig; \
    chown vk-model:vk-model /home/vk-model/.gitconfig; \
    python3 -I -m py_compile /usr/local/bin/vk-agent

# ── Tools the contract requires (fail the build if one is missing) ───────────
RUN set -eux; \
    for t in sh setsid nohup flock git python3 node npm claude java mvn setfacl sudo; do \
      command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; \
    done; \
    python3 --version; java -version 2>&1 | head -1; mvn -v | head -1; claude --version

USER coder
