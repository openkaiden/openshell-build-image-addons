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

# Runs inside the composed addon image (base + addon), offline.
set -eu

readonly libexec=/usr/local/libexec/claude-launcher
readonly key='openshell:resolve:env:v7_ANTHROPIC_API_KEY'
suffix=$(printf %s "${key}" | tail -c 20)

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

jq_value() {
    "${libexec}/jq" -c "$1" "$2"
}

# The binaries run.
claude --version | grep -q ' (Claude Code)$' || fail 'claude --version did not report Claude Code'
claude-agent-acp --version >/dev/null || fail 'claude-agent-acp --version failed'

# A bare claude reaches the launcher, and ACP sessions are pointed at it too.
[ "$(command -v claude)" = /usr/local/sbin/claude ] ||
    fail "a bare claude does not reach the launcher: $(command -v claude)"
[ -x /usr/local/bin/claude ] || fail 'the native CLI is missing from /usr/local/bin'
[ "${CLAUDE_CODE_EXECUTABLE}" = /usr/local/sbin/claude ] ||
    fail "CLAUDE_CODE_EXECUTABLE is ${CLAUDE_CODE_EXECUTABLE}"

# jq and flock belong to the launcher alone: they live in the private directory
# and are not installed next to the other binaries.
[ -x "${libexec}/jq" ] || fail "${libexec}/jq is missing"
[ -x "${libexec}/flock" ] || fail "${libexec}/flock is missing"
for helper in jq flock; do
    if [ -e "/usr/local/bin/${helper}" ] || [ -e "/usr/local/sbin/${helper}" ]; then
        fail "${helper} was installed outside the private launcher directory"
    fi
done

# A login shell restores the launcher directory when the image PATH dropped it,
# which is what Debian does for non-root users.
restored=$(
    PATH=/usr/local/bin:/usr/bin:/bin
    # shellcheck disable=SC1091 # the snippet only exists inside the image
    . /etc/profile.d/zz-claude-launcher-env.sh
    printf '%s' "${PATH}"
)
case "${restored}" in
    /usr/local/sbin:*) ;;
    *) fail "the profile snippet did not prepend /usr/local/sbin: ${restored}" ;;
esac
login_claude=$(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp /bin/sh -lc 'command -v claude' 2>/dev/null) ||
    fail 'a login shell could not resolve claude'
[ "${login_claude}" = /usr/local/sbin/claude ] ||
    fail "a login shell resolved claude to ${login_claude}"
# The adapter wrapper supplies CLAUDE_CODE_EXECUTABLE itself, because sandbox
# drivers do not all pass the image environment to the workload. Ask the adapter
# to resolve and run the CLI, which is the lookup the wrapper exists for: an
# initialize handshake alone returns before that probe.
[ -x /usr/local/libexec/claude-agent-acp ] || fail 'the real adapter is missing from /usr/local/libexec'
grep -q '^#!/bin/sh' /usr/local/bin/claude-agent-acp || fail 'claude-agent-acp is not the wrapper'
cli=$(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp claude-agent-acp --cli --version 2>/dev/null) ||
    fail 'the adapter could not resolve the CLI without its environment'
case "${cli}" in
    *'(Claude Code)') ;;
    *) fail "the adapter wrapper did not reach the CLI: ${cli}" ;;
esac

# A stub records what the launcher forwards to the CLI.
stub=/tmp/claude-launcher-stub
cat >"${stub}" <<'STUB'
#!/bin/sh
echo "argv:$*"
env
config="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
if [ -f "${config}" ]; then
  echo "approved:$(/usr/local/libexec/claude-launcher/jq -c '.customApiKeyResponses.approved // []' "${config}")"
  echo "rejected:$(/usr/local/libexec/claude-launcher/jq -c '.customApiKeyResponses.rejected // []' "${config}")"
fi
STUB
chmod 0755 "${stub}"


# The placeholder is approved in place and stays in ANTHROPIC_API_KEY.
home=$(mktemp -d)
out=$(HOME="${home}" ANTHROPIC_API_KEY="${key}" ANTHROPIC_AUTH_TOKEN='' \
    CLAUDE_REAL_EXECUTABLE="${stub}" claude --dangerously-skip-permissions)
printf '%s\n' "${out}" | grep -qx 'argv:--dangerously-skip-permissions' ||
    fail "the launcher changed the arguments: $(printf '%s\n' "${out}" | grep '^argv:')"
printf '%s\n' "${out}" | grep -qx "ANTHROPIC_API_KEY=${key}" ||
    fail 'the launcher dropped ANTHROPIC_API_KEY'
printf '%s\n' "${out}" | grep -Fqx "approved:[\"${suffix}\"]" ||
    fail "the launcher did not pre-approve the key: $(printf '%s\n' "${out}" | grep -E '^(approved|rejected):')"
printf '%s\n' "${out}" | grep -Fqx 'rejected:[]' ||
    fail 'the launcher left the key rejected'
if printf '%s\n' "${out}" | grep -q '^CLAUDE_API_KEY='; then fail 'the launcher set CLAUDE_API_KEY'; fi

# Only .claude.json is written: no lock file, no settings.
home=$(mktemp -d)
HOME="${home}" ANTHROPIC_API_KEY="${key}" CLAUDE_REAL_EXECUTABLE=/bin/true claude
[ -f "${home}/.claude.json" ] || fail 'the launcher did not write .claude.json'
if [ -e "${home}/.claude.json.lock" ]; then fail 'the launcher left a lock file behind'; fi
if [ -e "${home}/.claude/settings.json" ]; then fail 'the launcher wrote user settings'; fi

# Claude Code reads its global config from CLAUDE_CONFIG_DIR when it is set, and
# creates that directory on first use: so does the launcher.
home=$(mktemp -d)
custom=$(mktemp -d)/nested
HOME="${home}" CLAUDE_CONFIG_DIR="${custom}" ANTHROPIC_API_KEY="${key}" \
    CLAUDE_REAL_EXECUTABLE=/bin/true claude
[ -f "${custom}/.claude.json" ] || fail 'the launcher did not create CLAUDE_CONFIG_DIR'
[ "$(jq_value '.customApiKeyResponses.approved' "${custom}/.claude.json")" = "[\"${suffix}\"]" ] ||
    fail 'the launcher did not approve in a missing CLAUDE_CONFIG_DIR'
if [ -e "${home}/.claude.json" ]; then fail 'the launcher wrote the home directory config next to CLAUDE_CONFIG_DIR'; fi

# A symlinked config keeps its link and the target's mode.
linked=$(mktemp -d)
printf '{}\n' >"${linked}/config.json"
chmod 600 "${linked}/config.json"
ln -s config.json "${linked}/.claude.json"
HOME="${linked}" CLAUDE_CONFIG_DIR="${linked}" ANTHROPIC_API_KEY="${key}" \
    CLAUDE_REAL_EXECUTABLE=/bin/true claude
[ "$(readlink "${linked}/.claude.json")" = config.json ] || fail 'the launcher replaced the config symlink'
[ "$(stat -c %a "${linked}/config.json")" = 600 ] || fail 'the launcher changed the config mode'
[ "$(jq_value '.customApiKeyResponses.approved' "${linked}/config.json")" = "[\"${suffix}\"]" ] ||
    fail 'the launcher did not approve through the symlink'

# A read-only config keeps its mode: the temporary file is writable while jq
# runs and gets the original mode back before the rename.
readonly_dir=$(mktemp -d)
printf '{}\n' >"${readonly_dir}/.claude.json"
chmod 444 "${readonly_dir}/.claude.json"
HOME="${readonly_dir}" ANTHROPIC_API_KEY="${key}" CLAUDE_REAL_EXECUTABLE=/bin/true claude
[ "$(stat -c %a "${readonly_dir}/.claude.json")" = 444 ] ||
    fail 'the launcher changed the mode of a read-only config'
[ "$(jq_value '.customApiKeyResponses.approved' "${readonly_dir}/.claude.json")" = "[\"${suffix}\"]" ] ||
    fail 'the launcher did not approve in a read-only config'

# Two launches keep one approval and clear an earlier rejection, keeping the
# approvals of other keys.
twice=$(mktemp -d)
printf '{"customApiKeyResponses":{"approved":["other-key"],"rejected":["%s"]}}\n' "${suffix}" >"${twice}/.claude.json"
HOME="${twice}" ANTHROPIC_API_KEY="${key}" CLAUDE_REAL_EXECUTABLE=/bin/true claude
HOME="${twice}" ANTHROPIC_API_KEY="${key}" CLAUDE_REAL_EXECUTABLE=/bin/true claude
[ "$(jq_value '.customApiKeyResponses' "${twice}/.claude.json")" = \
    "{\"approved\":[\"other-key\",\"${suffix}\"],\"rejected\":[]}" ] ||
    fail "unexpected config after two launches: $(jq_value .customApiKeyResponses "${twice}/.claude.json")"

# Concurrent launches sharing a config serialize the read-modify-write, even
# through a symlink to the same directory.
shared=$(mktemp -d)
mkdir "${shared}/real"
ln -s real "${shared}/link"
i=0
while [ "${i}" -lt 6 ]; do
    dir="${shared}/real"
    [ $((i % 2)) -eq 0 ] || dir="${shared}/link"
    HOME="${shared}" CLAUDE_CONFIG_DIR="${dir}" CLAUDE_REAL_EXECUTABLE=/bin/true \
        ANTHROPIC_API_KEY="openshell:resolve:env:v7:shared${i}" claude &
    i=$((i + 1))
done
wait
[ "$(jq_value '.customApiKeyResponses.approved | length' "${shared}/real/.claude.json")" = 6 ] ||
    fail 'concurrent launches dropped an approval'

# An empty config yields no document from jq: warn and leave it alone.
empty=$(mktemp -d)
: >"${empty}/.claude.json"
HOME="${empty}" ANTHROPIC_API_KEY="${key}" CLAUDE_REAL_EXECUTABLE=/bin/true \
    claude 2>"${empty}/stderr"
grep -q 'could not pre-approve' "${empty}/stderr" || fail 'the launcher did not warn about an empty config'
if [ -s "${empty}/.claude.json" ]; then fail 'the launcher replaced an empty config'; fi

# A real key supplied by the caller keeps Claude Code's approval prompt.
home=$(mktemp -d)
out=$(HOME="${home}" ANTHROPIC_API_KEY=sk-ant-addon-test ANTHROPIC_AUTH_TOKEN='' \
    CLAUDE_REAL_EXECUTABLE="${stub}" claude --version)
printf '%s\n' "${out}" | grep -qx 'ANTHROPIC_API_KEY=sk-ant-addon-test' ||
    fail 'the launcher dropped a caller-supplied API key'
if printf '%s\n' "${out}" | grep -q '^approved:'; then
    fail 'the launcher pre-approved a caller-supplied API key'
fi

# An explicit gateway token wins and drops the API key, without an approval.
home=$(mktemp -d)
out=$(HOME="${home}" ANTHROPIC_API_KEY="${key}" ANTHROPIC_AUTH_TOKEN=sk-ant-gateway \
    CLAUDE_REAL_EXECUTABLE="${stub}" claude --version)
printf '%s\n' "${out}" | grep -qx 'ANTHROPIC_AUTH_TOKEN=sk-ant-gateway' ||
    fail 'the launcher dropped ANTHROPIC_AUTH_TOKEN'
if printf '%s\n' "${out}" | grep -qE '^(ANTHROPIC_API_KEY=|CLAUDE_API_KEY=|approved:)'; then
    fail 'the launcher kept an API key or an approval next to ANTHROPIC_AUTH_TOKEN'
fi

# A keyless launch leaves the environment and the config alone.
home=$(mktemp -d)
out=$(HOME="${home}" ANTHROPIC_AUTH_TOKEN='' CLAUDE_REAL_EXECUTABLE="${stub}" claude --version)
if printf '%s\n' "${out}" | grep -qE '^(ANTHROPIC_API_KEY=|CLAUDE_API_KEY=|approved:)'; then
    fail 'the launcher touched the environment or the config without a key'
fi
