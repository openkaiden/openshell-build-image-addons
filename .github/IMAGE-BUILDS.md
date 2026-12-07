<!--

Copyright (C) 2026 Red Hat, Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.

SPDX-License-Identifier: Apache-2.0
-->

# Image builds

Pull requests build one OCI image index per addon, with `linux/amd64` and
`linux/arm64` images. Recipes with libc variants have a separate pair of
images for each configured libc. Addons that work with either libc have just one
pair, without libc annotations.

A change to an addon's `build.yaml`, installer, `addon.yaml`, `inventory.yaml`,
or `test.sh` selects that addon. Changes to `scripts/install-bun.sh`
or `scripts/build-acp.sh` select Claude and Codex. Changes to
the shared catalogs, generator, generator schemas, verification tooling, build
workflows, or context ignore files select all addons. CI generates Containerfiles
for each selected addon and builds its complete index, including all supported
architectures and libc variants. When adding a dependency, update the PR trigger
paths and the shared path selection.
[PR trigger paths](workflows/pr-check.yaml) · [Image selection](scripts/image-matrix.sh)

## Verify an addon

Before publishing a PR preview or a `main` build, the Linux jobs compare every
addon variant with its checked-in `inventory.yaml`. Each path maps to `null` for
a regular file or to a string for a symlink target. The `common` mapping applies
to every variant. Entries in `variants` are keyed by architecture, with a libc
suffix for libc-specific addons. Declare each path either in `common` or in the
applicable variants. Paths and symlink targets use UTF-8.

The verification step selects `ubi10` and `alpine3` from the image catalog,
which records their `libc` values as `glibc` and `musl`. On `linux/amd64` and
`linux/arm64`, CI uses the latest stable `openshell-build-image` to apply each
addon to every compatible base.
A libc-specific variant uses bases with the same libc. An architecture-only
variant uses every configured base. Each variant must have a compatible base.
[Verification workflow](workflows/oci-image.yaml) · [Shared image catalog](../catalog/images.yaml)

CI checks that the target filesystem contains the addon payload and preserves
the other base entries. For directories in both the base and addon, the target
may retain either source's ownership and permissions. CI mounts the addon's
`test.sh` read-only and runs it with `/bin/sh` in a fresh target container
with networking disabled. The script can set up fixtures and make assertions
using POSIX shell syntax. A nonzero exit status or a three-minute timeout
fails verification.

To refresh an inventory after an intentional payload change, build the addon
index with [build-addon-index.sh](scripts/build-addon-index.sh) on Linux. For
example, use the following commands for GitHub CLI and review the inventory
diff before committing.

```bash
(
  set -e
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  run_id=${work##*/}
  export IMAGE_NAME="localhost/addon-check-github-cli-${run_id,,}"
  export BUILD_CONTEXT=.
  export VARIANTS_JSON='[{"containerfile":"addons/devtools/github-cli/Containerfile"}]'

  cargo run --locked --manifest-path tools/containerfile-gen/Cargo.toml -- \
    --output-dir "$BUILD_CONTEXT" --addon devtools/github-cli
  .github/scripts/build-addon-index.sh
  bash .github/scripts/verify-addon.sh inventory "${IMAGE_NAME}:next" > "$work/inventory.yaml"
  mv "$work/inventory.yaml" addons/devtools/github-cli/inventory.yaml
)
```

## Publish verified images

After a successful PR check, a separate workflow publishes the image artifacts to
`ghcr.io/<owner>/<repository>-<addon>/pr:<head-sha>`, including every architecture
and libc descriptor and provenance attestations. A preview check on the PR shows
each image reference.
This also works for fork PRs: the build uploads artifacts with read-only permissions,
and the publishing workflow copies the images without executing PR code.
The publishing workflow must exist on the default branch to receive `workflow_run`
events.

Pushes to `main` use the same addon selection rules, comparing the commits before
and after the entire push. Each selected addon index is published to
`ghcr.io/<owner>/<repository>-<addon>` with `next` and commit-SHA tags, plus
provenance attestations. If no build inputs changed, publishing is skipped.
Unchanged addons keep their existing tags; they do not get a tag for the new
commit. Manual runs rebuild and publish all addons, as do pushes whose previous
commit is unavailable (for example, when creating the branch).

Addons are organized as `addons/<category>/<addon>/`. For example,
`addons/agents/codex/` contains the Codex agent addon. Categories are directories
directly under `addons/`; add other categories alongside `agents/` as needed.
Both the PR and main build workflows discover addons in every category.

The addon directory name determines the image suffix, so moving an addon into a
category keeps its published image name unchanged. Addon names must be unique
across categories; discovery fails if supported addons share a name.

Configure the space-separated libc variants in the top-level `env` block of
[image-matrix.yaml](workflows/image-matrix.yaml):

```yaml
env:
  LIBC_VARIANTS: glibc musl
```

Remove an entry to disable it, or add an entry to enable a variant supported
by the build schema.
When adding a libc variant, select a base with a matching `libc` from
`catalog/images.yaml` in the verification step. Regenerate `inventory.yaml`
for each addon whose variants change.
Discovery reads the `variants` keys in each `build.yaml`. CI builds a generated
`addons/<category>/<addon>/Containerfile.<libc>` for every enabled key.
The default configuration builds these descriptors for a libc-specific addon:

| Platform | Libc annotation | Containerfile |
| --- | --- | --- |
| `linux/amd64` | `glibc` | `addons/<category>/<addon>/Containerfile.glibc` |
| `linux/arm64` | `glibc` | `addons/<category>/<addon>/Containerfile.glibc` |
| `linux/amd64` | `musl` | `addons/<category>/<addon>/Containerfile.musl` |
| `linux/arm64` | `musl` | `addons/<category>/<addon>/Containerfile.musl` |

Each libc-specific descriptor has an `ai.openkaiden.openshell-build-image.libc`
annotation on the index entry. Its image contains only that libc's files and its
own `ENV` settings. A consumer should inspect the index, match both the base image's
architecture and libc, and use the matching descriptor digest in its generated
build. It should copy the selected image's `ENV` settings into the final image
as well as its files, and fail if the index has libc annotations but no matching
entry.

For an addon that works with either libc, omit `variants` from `build.yaml`.
CI generates a plain `addons/<category>/<addon>/Containerfile` and builds it once
per architecture. The index entries omit the libc annotation. The GitHub CLI
addon packages the statically linked `gh` binary this way.

For addon indexes without libc annotations, consumers select by platform and copy
all files from the selected image root. This also supports images intended for a
single libc.

The build context is the repository root, so each Containerfile can copy shared
helpers from `scripts/` and its own installer from
`addons/<category>/<addon>/`. For a new addon, place its `build.yaml`,
`addon.yaml`, and installer under a category. Add `test.sh` and check in the
generated `inventory.yaml` beside it. Each addon image stores the generated
Containerfile used for its build at
`/usr/local/share/openshell-build-image-addons/<addon>/Containerfile`.
[Generate Containerfiles](../CONVENTIONS.md) · [Catalog metadata](../README.md#addon-catalog-metadata) · [Inventory generation](#verify-an-addon)

Each addon builds independently, so one failed build does not cancel the others.

To update an addon release, edit `metadata.version` in the addon's
`addon.yaml` and update the associated artifact checksums in the recipe or
installer.

Bun's release tag and installer URL live in `scripts/install-bun.sh`.
Each ACP adapter's release tag and expected commit SHA live in
`scripts/build-acp.sh`, which also constructs its repository URL.
Claude and Codex select their adapter by name after the agent installer runs.
For addons sourced from existing images, update the builder image digests in
`catalog/images.yaml` and the addon's `metadata.version`.
