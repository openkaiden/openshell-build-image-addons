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
# Claude Code's launcher lives in /usr/local/sbin, ahead of the native binary in
# /usr/local/bin, so that a bare `claude` pre-approves the injected API key
# before the CLI prompts for it.
#
# openshell-build-image appends an addon's PATH entries to the base image's, and
# the environment OpenShell gives an exec session does not always carry the image
# config. Debian's /etc/profile also hard-sets /usr/local/bin:/usr/bin:/bin for
# non-root users, dropping the launcher directory. /etc/profile sources this
# directory after it sets PATH, so restore it here. Remove this file once
# openshell-build-image can prepend an addon's PATH entries and exec sessions
# inherit the image environment.
case ":${PATH}:" in
    *:/usr/local/sbin:*) ;;
    *) PATH="/usr/local/sbin:${PATH}"; export PATH ;;
esac
