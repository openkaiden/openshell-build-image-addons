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

discover_images() {
  local recipe addon_dir addon variants images='[]'
  local -a libc_variants
  read -r -a libc_variants <<< "$LIBC_VARIANTS"
  for recipe in addons/*/*/build.yaml; do
    [[ -f "$recipe" ]] || continue
    addon_dir="${recipe%/*}"
    addon="${addon_dir##*/}"
    variants=$(yq -o=json '.' "$recipe" |
      jq -c --arg containerfile "${addon_dir}/Containerfile" --args '
        if has("variants") then
          [$ARGS.positional[] as $libc | select(.variants | has($libc)) |
            {libc: $libc, containerfile: ($containerfile + "." + $libc)}]
        else
          [{containerfile: $containerfile}]
        end
      ' "${libc_variants[@]}")
    if [[ "$variants" == '[]' ]]; then
      echo "::notice::Skipping ${addon_dir}: no enabled libc variants"
      continue
    fi
    if jq -e --arg suffix "$addon" 'any(.[]; .suffix == $suffix)' \
      <<< "$images" >/dev/null; then
      echo "::error::Duplicate addon name ${addon}: names must be unique across categories"
      exit 1
    fi
    images=$(jq -c \
      --arg suffix "$addon" \
      --arg context . \
      --arg directory "$addon_dir" \
      --argjson variants "$variants" \
      '. + [{suffix: $suffix, context: $context, directory: $directory, variants: $variants}]' \
      <<< "$images")
  done

  if [[ "$images" == '[]' ]]; then
    echo "::error::No supported addon build recipes found"
    exit 1
  fi
  echo "images=$images" >> "$GITHUB_OUTPUT"
}

select_images() {
  local images=$IMAGES_JSON diff_range changed_paths addons addon path
  if [[ "$CHANGED_ONLY" == true ]]; then
    if [[ -z "$BASE_SHA" ]] || ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
      echo "::notice::Base commit unavailable; selecting all images"
      echo "images=$images" >> "$GITHUB_OUTPUT"
      exit 0
    fi
    diff_range="$BASE_SHA..$HEAD_SHA"
    if [[ "$EVENT_NAME" == pull_request ]]; then
      diff_range="$BASE_SHA...$HEAD_SHA"
    fi
    changed_paths=$(git diff --name-only --no-renames "$diff_range" --)
    addons=$(
      while IFS= read -r path; do
        case "$path" in
          addons/*/*/build.yaml|addons/*/*/install.sh|\
          addons/*/*/addon.yaml|addons/*/*/inventory.yaml|addons/*/*/test.sh)
            addon="${path#addons/*/}"
            echo "${addon%%/*}"
            ;;
          scripts/install-bun.sh|scripts/build-acp.sh)
            printf '%s\n' claude codex
            ;;
          .github/workflows/pr-check.yaml|.github/workflows/next-build.yaml|\
          .github/workflows/image-matrix.yaml|\
          .github/workflows/oci-image.yaml|.github/scripts/build-addon-index.sh|\
          .github/scripts/verify-addon.sh|.github/scripts/image-matrix.sh|\
          catalog/images.yaml|catalog/tools.yaml|schemas/addon.schema.json|\
          schemas/build.schema.json|tools/containerfile-gen/*|\
          .containerignore|.dockerignore)
            echo '*'
            ;;
        esac
      done <<< "$changed_paths" | jq -Rsc 'split("\n") | map(select(length > 0)) | unique'
    )
    images=$(jq -c --argjson addons "$addons" \
      '[.[] | select(.suffix as $name | $addons | index("*") or index($name))]' \
      <<< "$images")
  fi
  echo "images=$images" >> "$GITHUB_OUTPUT"
}

case ${1:-} in
  discover) discover_images ;;
  select) select_images ;;
  *) printf 'Usage: %s {discover|select}\n' "$0" >&2; exit 1 ;;
esac
