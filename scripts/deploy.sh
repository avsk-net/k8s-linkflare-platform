#!/usr/bin/env bash
# Build the app image, load it into kind and install/upgrade the Helm release.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
VALUES="${VALUES:-values-dev.yaml}"

log "building ${IMAGE}"
docker build -q -t "${IMAGE}" "${ROOT}/app" >/dev/null
TAG="$(docker image inspect "${IMAGE}" --format '{{.Id}}' | cut -c8-19)"
docker tag "${IMAGE}" "linkflare:${TAG}"
kind load docker-image "linkflare:${TAG}" --name "${CLUSTER}" >/dev/null

log "helm upgrade --install linkflare (image tag ${TAG})"
helm upgrade --install linkflare "${ROOT}/charts/linkflare" -n "${NS}" --create-namespace \
  -f "${ROOT}/charts/linkflare/${VALUES}" \
  --set-string image.repository=linkflare --set-string image.tag="${TAG}" \
  "$@" --wait --timeout 12m
