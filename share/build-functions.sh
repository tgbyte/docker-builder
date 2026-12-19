#!/bin/bash

[[ "${_BUILD_FUNCTIONS:-""}" == "yes" ]] && return 0
_BUILD_FUNCTIONS=yes

echo "tgbyte/builder:$(cat /usr/local/etc/.builder-tag 2>/dev/null) - Git commit $(cat /usr/local/etc/.builder-commit) @ $(cat /usr/local/etc/.builder-commit-date)"

function registry_auth {
  if [ -e .docker-logged-in ]; then
    # First call (per job) creates+exports DOCKER_CONFIG/REGISTRY_AUTH_FILE; children inherit them.
    return 0
  fi

  DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}"
  REGISTRY_AUTH_FILE="${DOCKER_CONFIG}/config.json"
  export DOCKER_CONFIG REGISTRY_AUTH_FILE
  mkdir -p "${DOCKER_CONFIG}"

  if [ -n "$CI_REGISTRY_IMAGE" ]; then
    registry_auth_gitlab
  else
    registry_auth_docker_hub
  fi
}

# write_auth <registry-host> <username> <password>
function write_auth {
  local reg="$1" user="$2" pass="$3"
  local cfg="${REGISTRY_AUTH_FILE}"
  local token
  token=$(printf '%s:%s' "$user" "$pass" | base64 | tr -d '\n')
  if [ -s "$cfg" ]; then
    jq --arg reg "$reg" --arg auth "$token" \
      '.auths[$reg] = {auth: $auth}' "$cfg" > "${cfg}.tmp"
  else
    jq -n --arg reg "$reg" --arg auth "$token" \
      '{auths: {($reg): {auth: $auth}}}' > "${cfg}.tmp"
  fi
  mv "${cfg}.tmp" "$cfg"
}

function registry_auth_gitlab {
  if [ -n "$CI_REGISTRY_USER" ]; then
    echo "Detected GitLab Container registry - writing auth for CI_REGISTRY_USER..."
    write_auth "$CI_REGISTRY" "$CI_REGISTRY_USER" "$CI_REGISTRY_PASSWORD"
    if [ -n "$BUILD_HELM_CHART" ]; then
      helm registry login "$CI_REGISTRY" \
        --username "$CI_REGISTRY_USER" \
        --password "$CI_REGISTRY_PASSWORD"
    fi
  elif [ -n "$CI_DEPLOY_USER" ]; then
    echo "Detected GitLab Container registry - writing auth for CI_DEPLOY_USER..."
    write_auth "$CI_REGISTRY" "$CI_DEPLOY_USER" "$CI_DEPLOY_PASSWORD"
    helm registry login "$CI_REGISTRY" \
      --username "$CI_DEPLOY_USER" \
      --password "$CI_DEPLOY_PASSWORD"
  else
    echo "No credentials defined to login to GitLab Container Registry. See https://docs.gitlab.com/ee/ci/docker/using_docker_build.html#authenticating-to-the-container-registry for options."
    exit 1
  fi
  touch .docker-logged-in
}

function registry_auth_docker_hub {
  if [ -n "$DOCKER_HUB_USER" ]; then
    echo "Detected Docker Hub - writing auth for DOCKER_HUB_USER..."
    write_auth "https://index.docker.io/v1/" "$DOCKER_HUB_USER" "$DOCKER_HUB_PASSWORD"
    touch .docker-logged-in
  fi
}

function exit_if_image_present {
  if [ "$FORCE" == "1" ] || [ -n "$VULNERABLE" ]; then
    return 0
  fi

  echo "Checking if ${FULL_IMAGE} already exists..."
  registry_auth
  local manifest
  if ! manifest=$(skopeo inspect "docker://${FULL_IMAGE}" 2>/dev/null); then
    return 0
  fi

  # Version tags are immutable: existence alone means this version is
  # published. Without a current commit to compare against (local build
  # outside git), fall back to the same existence-only semantics.
  if [ -n "$VERSION" ] || [ -z "$ARG_GIT_COMMIT" ]; then
    echo "Docker image ${FULL_IMAGE} already exists - skipping build"
    write_build_skipped_report 1
    exit 0
  fi

  # Mutable tags (latest / branch names) always exist after the first push,
  # so compare the published image's revision label against the current
  # commit instead. Images from before the label was introduced rebuild once.
  local existing_commit
  existing_commit=$(jq -r '.Labels["org.opencontainers.image.revision"] // empty' <<< "$manifest")
  if [ "$existing_commit" == "$ARG_GIT_COMMIT" ]; then
    echo "Docker image ${FULL_IMAGE} already built from commit ${existing_commit} - skipping build"
    write_build_skipped_report 1
    exit 0
  fi
  echo "Docker image ${FULL_IMAGE} exists but was built from commit '${existing_commit:-unknown}' (current: ${ARG_GIT_COMMIT}) - rebuilding"
}

# write_build_skipped_report
#
# The template's build job publishes results/build.env as a dotenv report, so
# downstream jobs with `needs: artifacts: true` see BUILD_SKIPPED in their
# environment. infra/ci-k8s-deployment's bump-image-tag exits 0 on
# BUILD_SKIPPED=1 instead of failing on the results/metadata.json that a
# skipped build never writes -- nothing was built, so nothing is deployed
# (and a digest rolled back by hand in the config repo stays rolled back).
# build-image.sh writes BUILD_SKIPPED=0 after a real build so the file always
# exists.
function write_build_skipped_report {
  mkdir -p results
  echo "BUILD_SKIPPED=$1" > results/build.env
}

# sign_image <image@digest>
#
# Signs a pushed image with cosign when COSIGN_PRIVATE_KEY is set, and does
# nothing otherwise. COSIGN_PRIVATE_KEY is a File-type CI variable (the PEM is
# multi-line, so GitLab cannot mask it; COSIGN_PASSWORD, which cosign reads
# from the environment, is the masked half). Both are protected instance-level
# variables, so only pipelines on protected refs can sign.
#
# The signature is the legacy `sha256-<digest>.sig` tag next to the image, and
# nothing is uploaded to the public Rekor log: these are private images, and the
# log would publish their digests. Kyverno on k8s-fsn verifies it against the
# public key in k8s-config platform/kyverno/policies/verify-tgbyte-images.yaml.
#
# Only the index digest is signed, not each platform manifest: that is what a
# pod's image reference resolves to, and so what Kyverno looks up.
function sign_image {
  if [ -z "${COSIGN_PRIVATE_KEY:-}" ]; then
    echo "COSIGN_PRIVATE_KEY not set - not signing $1"
    return 0
  fi
  echo "Signing $1..."
  cosign sign --yes \
    --key "${COSIGN_PRIVATE_KEY}" \
    --use-signing-config=false \
    --tlog-upload=false \
    --new-bundle-format=false \
    -a "commit=${CI_COMMIT_SHA:-unknown}" \
    -a "pipeline=${CI_PIPELINE_URL:-local}" \
    "$1"
}

# helm_chart_version <chart dir>
#
# Prints the version to package the chart as.
#
# Default: 0.0.0-<short commit>. Every build is then a pre-release of the same
# version, and pre-releases sort by the text of the hash, so nothing can tell
# which chart is the newest; a consumer pins one by hand.
#
# HELM_CHART_SEMVER=1: <major>.<minor> from the chart's Chart.yaml, with the
# pipeline's IID as the patch level (0.1.0 in Chart.yaml, pipeline 412 ->
# 0.1.412). Later builds sort higher, so Renovate or an Argo CD version range
# can follow the chart. Only on the default branch: a branch build that
# outranked main would be picked up as the newest release, so those keep the
# default scheme, as does a build outside CI (no pipeline IID).
function helm_chart_version {
  local chart_dir="$1"
  local fallback
  fallback="0.0.0-${CI_COMMIT_SHORT_SHA:-$(git rev-parse --short HEAD)}"

  if [ "${HELM_CHART_SEMVER:-}" != "1" ] || [ -z "${CI_PIPELINE_IID:-}" ] \
    || [ "${CI_COMMIT_REF_NAME:-}" != "${CI_DEFAULT_BRANCH:-}" ]; then
    echo "$fallback"
    return 0
  fi

  local base
  base=$(yq '.version' "${chart_dir}/Chart.yaml")
  if [[ ! "$base" =~ ^([0-9]+)\.([0-9]+)\.[0-9]+$ ]]; then
    echo "HELM_CHART_SEMVER: version '${base}' in ${chart_dir}/Chart.yaml is not <major>.<minor>.<patch>" >&2
    return 1
  fi
  echo "${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${CI_PIPELINE_IID}"
}

# helm_chart_pin_image_digest <chart dir>
#
# Writes the digest of the image this job just pushed into the chart's
# values.yaml as image.digest, so the packaged chart deploys the image it was
# built with instead of whatever the mutable tag points at later. Applies only
# to charts that declare an empty image.digest; a chart without the key, or
# with a digest of its own, is packaged as it is. Without a pushed image
# (build-helm.sh run on its own, SKIP_DOCKER_PUSH) there is no digest to pin.
function helm_chart_pin_image_digest {
  local values="$1/values.yaml"
  local digest=""

  if [ -z "${SKIP_DOCKER_PUSH:-}" ] && [ -f results/metadata.json ]; then
    digest=$(jq -r '."containerimage.digest" // empty' results/metadata.json)
  fi
  if [ -z "$digest" ] || [ ! -f "$values" ]; then
    return 0
  fi
  if [ "$(yq '(.image // {}) | has("digest")' "$values")" != "true" ] \
    || [ -n "$(yq '.image.digest // ""' "$values")" ]; then
    return 0
  fi

  echo "Pinning image.digest in the chart to ${digest}"
  DIGEST="$digest" yq -i '.image.digest = strenv(DIGEST)' "$values"
}

function build_log {
  if [ "$VERBOSE" == "1" ]; then
    echo "$1"
  fi
}

# Route FROM base images through the Harbor proxy-cache when HARBOR_REGISTRY
# is set: rewrites each FROM in a processed copy of $DOCKERFILE (see
# harbor-rewrite.awk for the registry->project routing) and repoints DOCKERFILE
# at it. No-op when HARBOR_REGISTRY is empty.
function harbor_rewrite_dockerfile {
  [ -n "${HARBOR_REGISTRY:-}" ] || return 0

  if [ ! -f "$DOCKERFILE" ]; then
    build_log "HARBOR_REGISTRY set but Dockerfile '${DOCKERFILE}' not found - skipping Harbor rewrite"
    return 0
  fi

  HARBOR_PROCESSED_DOCKERFILE="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '${HARBOR_PROCESSED_DOCKERFILE}'" EXIT

  awk -v harbor="${HARBOR_REGISTRY%/}" \
    -f "$(dirname "${BASH_SOURCE[0]}")/harbor-rewrite.awk" \
    "$DOCKERFILE" > "${HARBOR_PROCESSED_DOCKERFILE}"

  DOCKERFILE="${HARBOR_PROCESSED_DOCKERFILE}"
  build_log "Routing base images through Harbor proxy-cache at ${HARBOR_REGISTRY}"
}

if [ -z "$IMAGE" ]; then
  if [ -n "$CI_REGISTRY_IMAGE" ]; then
    IMAGE=${CI_REGISTRY_IMAGE}
    build_log "Detected GitLab Container Registry using CI_REGISTRY_IMAGE env variable: ${IMAGE}"
  else
    IMAGE=${CI_PROJECT_PATH/docker/tgbyte}
    build_log "Publishing image on Docker Hub: ${IMAGE}"
  fi
fi

if [ -e .version ]; then
  build_log "Detected existing .version file"
  VERSION=$(cat .version)
elif [ -e .gitlab-ci/version.sh ]; then
  build_log "Determining version using .gitlab-ci/version.sh"
  VERSION=$(.gitlab-ci/version.sh)
  build_log "Detected version: ${VERSION}"
  echo "${VERSION}" > .version
else
  build_log "Cannot determine version"
fi

if [ -z "$TAG" ]; then
  if [ -n "$VERSION" ]; then
    TAG="$VERSION"
  else
    case ${CI_COMMIT_REF_NAME} in
    master|main)
      TAG="latest"
      ;;
    *)
      TAG=${CI_COMMIT_REF_NAME//[^0-9A-Za-z_.\-]/-}
      ;;
    esac
  fi
fi

if [ -z "$PLATFORMS" ]; then
  if [ "$MULTIARCH" == "1" ]; then
    PLATFORMS="linux/amd64,linux/arm64"
  else
    PLATFORMS="linux/amd64"
  fi
fi

if [ -z "$BUILD_DIR" ]; then
  BUILD_DIR="."
fi

if [ -z "$DOCKERFILE" ]; then
  DOCKERFILE="${BUILD_DIR}/Dockerfile"
fi

if [ -z "$HELM_CHART_NAME" ]; then
  HELM_CHART_NAME="${CI_PROJECT_NAME}"
fi

if [ -z "$HELM_CHART_DIR" ]; then
  HELM_CHART_DIR="${BUILD_DIR}/charts/${HELM_CHART_NAME}"
fi

if [ -d "$HELM_CHART_DIR" ]; then
  BUILD_HELM_CHART="1"
fi

# shellcheck disable=SC2034
FULL_IMAGE="$IMAGE":"$TAG"
# shellcheck disable=SC2034
HELM_CHART_IMAGE="oci://${IMAGE}/helm"

# Populate the builder-image banner (baked into .builder-commit* via the
# Dockerfile GIT_COMMIT/GIT_COMMIT_DATE args). These MUST be exported: the
# ARG_* -> build-arg harvester below reads `env -0`, which only lists exported
# variables, so a plain assignment here silently yields empty build args.
# Prefer GitLab's predefined vars (always set in CI and immune to the git
# "dubious ownership" issues the rootless build can hit); fall back to git for
# local builds. `|| true` so a missing git repo degrades the banner instead of
# aborting the build.
export ARG_GIT_COMMIT="${CI_COMMIT_SHORT_SHA:-$(git rev-parse --short HEAD 2>/dev/null || true)}"
export ARG_GIT_COMMIT_DATE="${CI_COMMIT_TIMESTAMP:-$(git show -s --format=%cd 2>/dev/null || true)}"

declare -a BUILD_OPTS
while IFS='=' read -r -d '' n v; do
    BUILD_OPTS+=("--opt")
    BUILD_OPTS+=("build-arg:$n=$v")
done < <(env -0 | grep -z '^ARG_' | sed -rze 's/^ARG_//')

# Stamp the source commit as an OCI label via the dockerfile frontend (works
# without the Dockerfile declaring anything); exit_if_image_present compares
# it to decide whether a mutable tag is already up to date.
if [ -n "$ARG_GIT_COMMIT" ]; then
  BUILD_OPTS+=("--opt" "label:org.opencontainers.image.revision=${ARG_GIT_COMMIT}")
fi

if [ ! -e .trivy-run ] && [ "${SKIP_TRIVY}" != "1" ]; then
  build_log "Trivy did not run - forcing build"
  # shellcheck disable=SC2034
  FORCE="1"
fi

if [ -e .trivy-vulnerable ]; then
  build_log "Trivy detected vulnerabilities - forcing build"
  # shellcheck disable=SC2034
  VULNERABLE="1"
fi

if [ -z "${QUIET}" ]; then
  echo "*** IMAGE BUILD SETTINGS ***"
  echo "============================"
  echo "IMAGE: $IMAGE"
  echo "TAG: $TAG"
  echo "PLATFORMS: $PLATFORMS"
  echo BUILD_OPTS: "${BUILD_OPTS[@]}"
  echo "BUILD_DIR: $BUILD_DIR"
  echo "DOCKERFILE: $DOCKERFILE"
  echo "FORCE: $FORCE"
  echo "MULTIARCH: $MULTIARCH"
  echo "VERSION: $VERSION"
  echo "VULNERABLE: $VULNERABLE"
  echo "BUILD_HELM_CHART: $BUILD_HELM_CHART"
  echo "============================"
fi
