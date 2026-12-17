#!/bin/sh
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
#
# claude-agent-acp is compiled with bun, so it cannot resolve the Claude CLI from
# the @anthropic-ai/claude-agent-sdk package the way the SDK does: it reads
# CLAUDE_CODE_EXECUTABLE instead. The image declares that variable, but sandbox
# drivers do not all pass an image's environment to the workload (the OpenShell
# VM driver carries only boot metadata into the guest, the docker driver replaces
# the image environment, and only podman happens to merge it), so an ACP session
# would start without it and fail with "Cannot find package
# '@anthropic-ai/claude-agent-sdk' imported from /$bunfs/root/claude-agent-acp".
#
# Set the value here instead of depending on the environment. The real adapter
# stays in /usr/local/libexec, so a bare `claude-agent-acp` reaches this wrapper
# through PATH. The process that talks to the network is still the CLI at
# /usr/local/bin/claude, which is what OpenShell network policies match.
: "${CLAUDE_CODE_EXECUTABLE:=/usr/local/sbin/claude}"
export CLAUDE_CODE_EXECUTABLE
exec /usr/local/libexec/claude-agent-acp "$@"
