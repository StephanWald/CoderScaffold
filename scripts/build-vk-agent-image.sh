#!/usr/bin/env bash
# scripts/build-vk-agent-image.sh - build the pre-built workspace image of the vk-agent template.
#
# Usage: scripts/build-vk-agent-image.sh            (on the Coder host; needs Docker)
#
# Two steps:
#   1. templates/java-fullstack/Dockerfile with JDK=oracle-25   -> vk-agent-base:<tag>
#   2. templates/vk-agent/Dockerfile FROM that base            -> vk-agent-workspace:<tag>, also tagged :current
# Prints the image ID last. Push the template with it, so every workspace uses exactly this image:
#   coder templates push vk-agent --directory templates/vk-agent --variable agent_image=<id> --yes
#
# Overridable: JDK (oracle-25; Oracle no longer serves JDK 21 under the free licence, its "latest" URL is 404), MAVEN_VERSION (3.9.16), BASE_IMAGE (enterprise-base pinned by digest),
# CLAUDE_CODE_VERSION (the Dockerfile default), TAG (UTC timestamp).
# Exit codes: 0 built, 1 a build failed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

JDK="${JDK:-oracle-25}"
MAVEN_VERSION="${MAVEN_VERSION:-3.9.16}"
# Oracle JDK: "latest" of the major by default. To pin a release (25.0.5 was pinned on 2026-12-11 while the app's
# webforJ 25.12 could not parse the four-part version of 25.0.5.1; webforJ 26.02 fixed it), set ORACLE_JDK_VERSION
# and both checksums from https://download.oracle.com/java/<major>/archive/jdk-<version>_linux-<arch>_bin.tar.gz.sha256
ORACLE_JDK_VERSION="${ORACLE_JDK_VERSION:-}"
ORACLE_JDK_SHA256_X64="${ORACLE_JDK_SHA256_X64:-}"
ORACLE_JDK_SHA256_AARCH64="${ORACLE_JDK_SHA256_AARCH64:-}"
BASE_IMAGE="${BASE_IMAGE:-codercom/enterprise-base:ubuntu@sha256:afbd1a878774663511c036ce43fbd85200ab4d14ad2bb42dc3beb1219b058ce7}"
TAG="${TAG:-$(date -u +%Y%m%d%H%M)}"

# The java-fullstack Dockerfile COPYs the self-test, which push-templates.sh normally stages.
cp "${ROOT}/scripts/claude-share-selftest.sh" "${ROOT}/templates/java-fullstack/claude-share-selftest.sh"

echo "== step 1: vk-agent-base:${TAG} (java-fullstack, JDK=${JDK} ${ORACLE_JDK_VERSION})"
docker build \
  --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
  --build-arg "JDK=${JDK}" \
  --build-arg "MAVEN_VERSION=${MAVEN_VERSION}" \
  --build-arg "ORACLE_JDK_VERSION=${ORACLE_JDK_VERSION}" \
  --build-arg "ORACLE_JDK_SHA256_X64=${ORACLE_JDK_SHA256_X64}" \
  --build-arg "ORACLE_JDK_SHA256_AARCH64=${ORACLE_JDK_SHA256_AARCH64}" \
  -t "vk-agent-base:${TAG}" \
  "${ROOT}/templates/java-fullstack"

echo "== step 2: vk-agent-workspace:${TAG}"
extra=()
if [[ -n "${CLAUDE_CODE_VERSION:-}" ]]; then
  extra+=(--build-arg "CLAUDE_CODE_VERSION=${CLAUDE_CODE_VERSION}")
fi
docker build \
  --build-arg "BASE_IMAGE=vk-agent-base:${TAG}" \
  "${extra[@]}" \
  -t "vk-agent-workspace:${TAG}" \
  "${ROOT}/templates/vk-agent"
docker tag "vk-agent-workspace:${TAG}" vk-agent-workspace:current

id="$(docker image inspect -f '{{.Id}}' "vk-agent-workspace:${TAG}")"
echo "== built vk-agent-workspace:${TAG}"
echo "agent_image=${id}"
