#!/usr/bin/env bash
#
# Copyright (C) 2026 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

# Configure the Claude Code installer and launcher helper releases below.
readonly CLAUDE_INSTALL_URL="https://claude.ai/install.sh"

readonly JQ_VERSION="jq-1.7.1"
readonly JQ_RELEASE_URL="https://github.com/jqlang/jq/releases/download"

# Static release binaries: they run on both the glibc and the musl variant.
readonly JQ_SHA256_AMD64="5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5"
readonly JQ_SHA256_ARM64="4dd2d8a0661df0b22f1bb9a1f9830f06b6f3b8f7d91211a1ef5d7c4f06a8b4a5"

# Nothing else to configure below this line.
claude_code_version="${ADDON_VERSION:?Set ADDON_VERSION from addon.yaml}"
export HOME=/tmp

mkdir -p /tmp/rootfs

curl -fsSL "${CLAUDE_INSTALL_URL}" | bash -s -- "${claude_code_version}"
install -D -m 0755 "$(readlink -f "${HOME}/.local/bin/claude")" /tmp/rootfs/usr/local/bin/claude

# jq and flock edit and serialize Claude Code's global config at launch. Keep
# them in a private directory instead of installing them as packages, so they
# are not on PATH for anything else in the image.
readonly libexec="/tmp/rootfs/usr/local/libexec/claude-launcher"

case "$(uname -m)" in
    x86_64)
        jq_arch=amd64
        jq_sha256="${JQ_SHA256_AMD64}"
        ;;
    aarch64)
        jq_arch=arm64
        jq_sha256="${JQ_SHA256_ARM64}"
        ;;
    *)
        printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2
        exit 1
        ;;
esac

mkdir -p "${libexec}"
curl -fsSL "${JQ_RELEASE_URL}/${JQ_VERSION}/jq-linux-${jq_arch}" --output "${libexec}/jq"
# Compare the digest by hand: BusyBox sha256sum has no --check --status.
jq_digest=$(sha256sum "${libexec}/jq" | cut -d ' ' -f 1)
[ "${jq_digest}" = "${jq_sha256}" ] ||
    { printf 'jq digest mismatch: %s\n' "${jq_digest}" >&2; exit 1; }
chmod 0755 "${libexec}/jq"

# flock comes from util-linux, which the recipe installs: util-linux-core on the
# glibc builder, util-linux on the musl one. Both put it outside /usr/bin.
flock_path=$(PATH="/usr/sbin:/usr/bin:/sbin:/bin" command -v flock) ||
    { printf 'flock not found\n' >&2; exit 1; }
install -D -m 0755 "${flock_path}" "${libexec}/flock"
