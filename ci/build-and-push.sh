#!/usr/bin/env bash
# CI Step 1 (UNTRUSTED PR CODE BOUNDARY): runs unit tests and pushes an
# immutable pr-<sha> container image via daemonless Jib.
#
# Security posture:
#   - Runs with automountServiceAccountToken=false (zero Kubernetes API access)
#   - Does NOT mount sealed holdout scenarios
#   - Does NOT include kubectl or gh CLI
#   - Receives only OCI registry push credentials (no GitOps write token)
#
# Required environment variables:
#   COMMIT_SHA          Commit SHA of the PR head
#   REGISTRY_TOKEN      OCI registry push token (GHCR packages:write)
#
# Optional environment variables:
#   IMAGE_REPO          Target OCI image repo (default: ghcr.io/cloud-native-dark-factory/dark-factory-dashboard)
#   REGISTRY_USER       OCI registry username (default: x-access-token)
#   OUTPUT_IMAGE_FILE   File path to write the built image ref (for Argo/Tekton output passing)

set -euo pipefail

: "${COMMIT_SHA:?COMMIT_SHA is required}"
: "${REGISTRY_TOKEN:?REGISTRY_TOKEN is required}"

if [[ ! "$COMMIT_SHA" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
  echo "Invalid COMMIT_SHA: must be 7-40 hex characters" >&2
  exit 1
fi

SHORT_SHA="${COMMIT_SHA:0:12}"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/cloud-native-dark-factory/dark-factory-dashboard}"
REGISTRY_USER="${REGISTRY_USER:-x-access-token}"
CANDIDATE_TAG="pr-${SHORT_SHA}"
CANDIDATE_IMAGE="${IMAGE_REPO}:${CANDIDATE_TAG}"

printf '[%s] Step 1 (untrusted build): running ./mvnw test and pushing %s via Jib\n' \
  "$(date -u +%H:%M:%S)" "$CANDIDATE_IMAGE"

./mvnw test -B
./mvnw package -B -DskipTests \
  -Dquarkus.container-image.push=true \
  -Dquarkus.container-image.tag="${CANDIDATE_TAG}" \
  -Dquarkus.container-image.username="${REGISTRY_USER}" \
  -Dquarkus.container-image.password="${REGISTRY_TOKEN}"

printf '[%s] Built and pushed %s\n' "$(date -u +%H:%M:%S)" "$CANDIDATE_IMAGE"
