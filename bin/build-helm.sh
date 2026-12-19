#!/bin/bash -ex

# shellcheck disable=SC1091
source "$(dirname "$0")/../share/build-functions.sh"

IMAGE_NAME="${HELM_CHART_IMAGE}"

registry_auth

echo "Building Helm chart ${IMAGE_NAME}..."

# Package a copy: the image digest is written into its values.yaml below, and
# the checkout stays as committed.
WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '${WORK_DIR}'" EXIT
CHART_DIR="${WORK_DIR}/${HELM_CHART_NAME}"
cp -a "$HELM_CHART_DIR" "$CHART_DIR"

helm dependency build "$CHART_DIR"

HELM_CHART_VERSION="$(helm_chart_version "$CHART_DIR")"
APP_VERSION="$TAG"

helm_chart_pin_image_digest "$CHART_DIR"

helm package "$CHART_DIR" \
  --version "$HELM_CHART_VERSION" \
  --app-version "$APP_VERSION"

if [ -z "${SKIP_DOCKER_PUSH}" ]; then
  echo "Pushing Helm chart ${IMAGE_NAME}..."
  helm push "${HELM_CHART_NAME}-${HELM_CHART_VERSION}.tgz" "$IMAGE_NAME"
fi
