#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Stages @material/material-color-utilities to the OSS Exit Gate Artifact
# Registry and uploads a version-scoped release manifest to trigger public npm
# publication.
#
# Prerequisites:
#   - Run from the `typescript/` directory with `npm`, `jq`, and `gcloud` installed.
#   - Authenticate `gcloud` with an identity authorized to write to
#     `oss-exit-gate-prod` Artifact Registry and upload manifests to GCS.
#
# Flow:
#   1. Build and pack the tarball locally before reading cloud credentials.
#   2. Validate the packed tarball contents (built entry present, no credentials).
#   3. Remove any previously staged copy of this exact version in Artifact Registry.
#   4. Publish the tarball to Artifact Registry using a short-lived OAuth token
#      in an isolated temp `.npmrc`, then immediately remove that `.npmrc`.
#   5. Upload an immutable `publish_all: false` manifest to GCS to trigger publishing.

set -euo pipefail
umask 077

AR_PROJECT="oss-exit-gate-prod"
AR_LOCATION="us"
AR_REPO="material-color-utilities--npm"
REGISTRY_HOST="us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}"
REGISTRY_URL="https://${REGISTRY_HOST}/"
MANIFEST_BUCKET="gs://oss-exit-gate-prod-projects-bucket/material-color-utilities/npm/manifests"

work_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mcu-exit-gate.XXXXXX")"
cleanup() {
  rm -rf "${work_dir}"
}
# Trap EXIT, INT, and TERM so temporary tokens and artifacts are always cleaned
# up even if the release script is interrupted.
trap cleanup EXIT INT TERM

pkg_name="$(jq -er '.name' package.json)"
pkg_version="$(jq -er '.version' package.json)"
if [ "${pkg_name}" != "@material/material-color-utilities" ]; then
  echo "Unexpected package name '${pkg_name}'" >&2
  exit 1
fi

npm run build

# Pack before fetching cloud credentials so auth artifacts cannot be bundled.
pack_dir="${work_dir}/pack"
mkdir -p "${pack_dir}"
npm pack --ignore-scripts --pack-destination "${pack_dir}" >/dev/null
shopt -s nullglob
tarballs=("${pack_dir}"/*.tgz)
if [ "${#tarballs[@]}" -ne 1 ]; then
  echo "Expected exactly 1 packed tarball in ${pack_dir}, found ${#tarballs[@]}" >&2
  exit 1
fi
tarball="${tarballs[0]}"

# Verify the compiled entry point is included and fail closed if any credential
# file, .npmrc, or release manifest was accidentally packed into the tarball.
tar_entries="$(tar -tzf "${tarball}")"
if ! printf '%s\n' "${tar_entries}" | grep -Fxq 'package/index.js'; then
  echo "Expected built entry package/index.js in tarball: ${tarball}" >&2
  exit 1
fi
if printf '%s\n' "${tar_entries}" | grep -Eq '(^|/)(gha-creds-[^/]*\.json|\.npmrc|manifest\.json)$'; then
  echo "Unexpected credential or manifest file detected in tarball: ${tarball}" >&2
  exit 1
fi

# Remove only a previously staged copy of this exact version so retries succeed
# without touching other versions. Match bare names, raw resource suffixes, and
# URL-encoded suffixes because Artifact Registry may return scoped npm package
# identifiers (e.g. @material/...) in either raw or percent-encoded form.
existing_pkg="$(gcloud artifacts packages list \
  --project="${AR_PROJECT}" \
  --location="${AR_LOCATION}" \
  --repository="${AR_REPO}" \
  --format=json | jq -r --arg pkg "${pkg_name}" \
    '.[] | select(.name == $pkg or (.name | endswith("/packages/" + $pkg)) or (.name | endswith("/packages/" + ($pkg | @uri)))) | .name')"

if [ -n "${existing_pkg}" ]; then
  existing_ver="$(gcloud artifacts versions list \
    --project="${AR_PROJECT}" \
    --location="${AR_LOCATION}" \
    --repository="${AR_REPO}" \
    --package="${pkg_name}" \
    --format=json | jq -r --arg ver "${pkg_version}" \
      '.[] | select(.name == $ver or (.name | endswith("/versions/" + $ver)) or (.name | endswith("/versions/" + ($ver | @uri)))) | .name')"
  if [ -n "${existing_ver}" ]; then
    # Use --delete-tags --quiet to clear only the colliding version and its npm
    # dist-tags in staging without interactive prompts.
    gcloud artifacts versions delete "${pkg_version}" \
      --project="${AR_PROJECT}" \
      --location="${AR_LOCATION}" \
      --repository="${AR_REPO}" \
      --package="${pkg_name}" \
      --delete-tags \
      --quiet
  fi
fi

# Authenticate using `gcloud auth print-access-token` and an isolated temp
# .npmrc (instead of `npx google-artifactregistry-auth`) to avoid pulling
# external npm packages at publish time and to keep credentials out of $HOME
# and the repository working tree.
ACCESS_TOKEN="$(gcloud auth print-access-token)"
if [ -z "${ACCESS_TOKEN}" ]; then
  echo "Failed to obtain OAuth access token from gcloud." >&2
  exit 1
fi
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  echo "::add-mask::${ACCESS_TOKEN}"
fi

npmrc_path="${work_dir}/exit-gate.npmrc"
manifest_path="${work_dir}/manifest.json"
cat <<NPMRC > "${npmrc_path}"
registry=${REGISTRY_URL}
//${REGISTRY_HOST}/:_authToken=${ACCESS_TOKEN}
//${REGISTRY_HOST}/:always-auth=true
NPMRC

# Pass --provenance=false because Artifact Registry does not accept npm
# provenance attestations; remove the temporary .npmrc immediately afterwards.
NPM_CONFIG_USERCONFIG="${npmrc_path}" npm publish "${tarball}" \
  --ignore-scripts \
  --registry="${REGISTRY_URL}" \
  --access public \
  --provenance=false
rm -f "${npmrc_path}"

# Emit an explicit publish_all: false manifest scoped to this single package
# version (splitting @scope into namespace and bare package name as required
# by OSS Exit Gate).
jq -n \
  --arg pkg "${pkg_name}" \
  --arg ver "${pkg_version}" \
  '(if ($pkg | test("^@[^/]+/[^/]+$"))
    then ($pkg | split("/") | { namespace: .[0], name: .[1] })
    else { namespace: "", name: $pkg }
  end) as $p
  | {
    publish_all: false,
    publishing_groups: [
      (if $p.namespace != "" then { namespace: $p.namespace } else {} end) + {
        packages: [
          { name: $p.name, version: $ver }
        ]
      }
    ]
  }' > "${manifest_path}"

# Use --if-generation-match=0 so manifest uploads are atomic and never overwrite
# an existing release request object in GCS.
timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
gcloud storage cp --if-generation-match=0 \
  "${manifest_path}" \
  "${MANIFEST_BUCKET}/manifest-${pkg_version}-${timestamp}-$$.json"

echo "Release manifest uploaded for ${pkg_name}@${pkg_version}. npm publication will complete asynchronously."
