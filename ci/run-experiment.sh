#!/usr/bin/env bash
# CI-agnostic Phase 5 A/B experiment orchestrator.
# Launches a two-variant Argo Rollouts Experiment (baseline vs candidate),
# polls kubernetes-agent POST /experiment/evaluate for statistical conversion
# lift and System One health guardrails, and either promotes the winning image
# into dark-factory-gitops/workloads/quarkus-rollouts-demo/base/rollout.yaml
# or discards the candidate cleanly without degrading production.
#
# Runs inside the minimal trusted dark-factory-ci image (zero untrusted code).
#
# Optional environment variables:
#   EXPERIMENT_NAME       Experiment CR name (default: streamline-trial-signup)
#   APP_NAMESPACE         Target namespace (default: quarkus-demo)
#   BASELINE_VARIANT      Baseline variant label (default: baseline)
#   CANDIDATE_VARIANT     Candidate variant label (default: single-step)
#   BASELINE_IMAGE        Baseline image ref (default: ghcr.io/cloud-native-dark-factory/dark-factory-dashboard:v1.stable)
#   CANDIDATE_IMAGE       Candidate image ref (default: ghcr.io/cloud-native-dark-factory/dark-factory-dashboard:v6.single-step)
#   APP_REPO              App repo slug for dark-factory-spec.yaml (default: cloud-native-dark-factory/dark-factory-dashboard)
#   GITOPS_REPO           GitOps repo slug for promotion PR (default: cloud-native-dark-factory/dark-factory-gitops)
#   AGENT_URL             kubernetes-agent URL (default: http://kubernetes-agent.openshift-gitops.svc.cluster.local:8080)
#   DURATION_SECONDS      Max experiment evaluation window in seconds (default: 180)
#   POLL_INTERVAL         Seconds between POST /experiment/evaluate polls (default: 20)
#   AUTO_MERGE            Set to "true" to auto-merge winning GitOps PR (default: false)
#   GITHUB_TOKEN          Scoped GitHub token (required when AUTO_MERGE=true or fetching private spec)

set -euo pipefail

EXPERIMENT_NAME="${EXPERIMENT_NAME:-streamline-trial-signup}"
APP_NAMESPACE="${APP_NAMESPACE:-quarkus-demo}"
BASELINE_VARIANT="${BASELINE_VARIANT:-baseline}"
CANDIDATE_VARIANT="${CANDIDATE_VARIANT:-single-step}"
BASELINE_IMAGE="${BASELINE_IMAGE:-ghcr.io/cloud-native-dark-factory/dark-factory-dashboard:v1.stable}"
CANDIDATE_IMAGE="${CANDIDATE_IMAGE:-ghcr.io/cloud-native-dark-factory/dark-factory-dashboard:v6.single-step}"
APP_REPO="${APP_REPO:-cloud-native-dark-factory/dark-factory-dashboard}"
GITOPS_REPO="${GITOPS_REPO:-cloud-native-dark-factory/dark-factory-gitops}"
AGENT_URL="${AGENT_URL:-http://kubernetes-agent.openshift-gitops.svc.cluster.local:8080}"
DURATION_SECONDS="${DURATION_SECONDS:-180}"
POLL_INTERVAL="${POLL_INTERVAL:-20}"
AUTO_MERGE="${AUTO_MERGE:-false}"

if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  export GH_TOKEN="$GITHUB_TOKEN"
fi

# Validate inputs before YAML/sed interpolation.
for val in "$EXPERIMENT_NAME" "$APP_NAMESPACE" "$BASELINE_VARIANT" "$CANDIDATE_VARIANT"; do
  if [[ ! "$val" =~ ^[a-z0-9-]+$ ]]; then
    echo "Invalid identifier: $val" >&2
    exit 1
  fi
done
for img in "$BASELINE_IMAGE" "$CANDIDATE_IMAGE"; do
  if [[ ! "$img" =~ ^[a-zA-Z0-9._:/@-]+$ ]]; then
    echo "Invalid image reference: $img" >&2
    exit 1
  fi
done
for slug in "$APP_REPO" "$GITOPS_REPO"; do
  if [[ ! "$slug" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]]; then
    echo "Invalid GitHub repo slug: $slug" >&2
    exit 1
  fi
done

KUBECTL="${KUBECTL:-$(command -v oc || command -v kubectl)}"

log() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

cleanup() {
  log "Cleaning up Experiment/${EXPERIMENT_NAME} in ${APP_NAMESPACE}"
  "$KUBECTL" delete experiment "$EXPERIMENT_NAME" -n "$APP_NAMESPACE" --ignore-not-found=true >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 1. Load dark-factory-spec.yaml (local file if present, otherwise decoded from GitHub contents API).
SPEC_YAML=""
if [[ -f "${SPEC_FILE:-dark-factory-spec.yaml}" ]]; then
  SPEC_YAML="$(cat "${SPEC_FILE:-dark-factory-spec.yaml}")"
elif command -v gh >/dev/null 2>&1 && [[ -n "${GH_TOKEN:-}" ]]; then
  SPEC_YAML="$(gh api "repos/${APP_REPO}/contents/dark-factory-spec.yaml" \
    --jq '.content | gsub("\n"; "") | @base64d' 2>/dev/null || true)"
fi

# 2. Launch two-variant Argo Rollouts Experiment.
log "Launching Experiment/${EXPERIMENT_NAME}: ${BASELINE_VARIANT} (${BASELINE_IMAGE}) vs ${CANDIDATE_VARIANT} (${CANDIDATE_IMAGE})"
"$KUBECTL" delete experiment "$EXPERIMENT_NAME" -n "$APP_NAMESPACE" --ignore-not-found=true >/dev/null 2>&1 || true
"$KUBECTL" apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Experiment
metadata:
  name: ${EXPERIMENT_NAME}
  namespace: ${APP_NAMESPACE}
  labels:
    dark-factory.io/experiment: ${EXPERIMENT_NAME}
spec:
  duration: ${DURATION_SECONDS}s
  scaleDownDelaySeconds: 15
  templates:
    - name: ${BASELINE_VARIANT}
      replicas: 2
      selector:
        matchLabels:
          app: quarkus-demo
          variant: ${BASELINE_VARIANT}
      template:
        metadata:
          labels:
            app: quarkus-demo
            variant: ${BASELINE_VARIANT}
        spec:
          serviceAccountName: quarkus-demo
          automountServiceAccountToken: false
          containers:
            - name: quarkus-demo
              image: ${BASELINE_IMAGE}
              imagePullPolicy: Always
              ports:
                - name: http
                  containerPort: 8080
              env:
                - name: APP_VARIANT
                  value: ${BASELINE_VARIANT}
    - name: ${CANDIDATE_VARIANT}
      replicas: 2
      selector:
        matchLabels:
          app: quarkus-demo
          variant: ${CANDIDATE_VARIANT}
      template:
        metadata:
          labels:
            app: quarkus-demo
            variant: ${CANDIDATE_VARIANT}
        spec:
          serviceAccountName: quarkus-demo
          automountServiceAccountToken: false
          containers:
            - name: quarkus-demo
              image: ${CANDIDATE_IMAGE}
              imagePullPolicy: Always
              ports:
                - name: http
                  containerPort: 8080
              env:
                - name: APP_VARIANT
                  value: ${CANDIDATE_VARIANT}
EOF

# Allow variant pods to become Ready and Prometheus 5s PodMonitor to accumulate initial samples.
sleep 25

# 3. Poll kubernetes-agent POST /experiment/evaluate until winner or duration end.
START_TS="$(date +%s)"
DEADLINE=$((START_TS + DURATION_SECONDS))
DECISION="continue"
RESPONSE=""

while true; do
  NOW="$(date +%s)"
  FINAL="false"
  if (( NOW >= DEADLINE )); then
    FINAL="true"
  fi

  PAYLOAD="$(jq -nc \
    --arg ns "$APP_NAMESPACE" \
    --arg baseSel "variant=${BASELINE_VARIANT}" \
    --arg candSel "variant=${CANDIDATE_VARIANT}" \
    --arg spec "$SPEC_YAML" \
    --argjson final "$FINAL" \
    '{
      namespace: $ns,
      baselineSelector: $baseSel,
      candidateSelector: $candSel,
      specYaml: $spec,
      finalMeasurement: $final
    }')"

  RESP_FILE="$(mktemp)"
  HTTP_CODE="$(curl -s -o "$RESP_FILE" -w '%{http_code}' -X POST "${AGENT_URL}/experiment/evaluate" \
    -H 'Content-Type: application/json' \
    -d "$PAYLOAD" || echo "000")"
  RESPONSE="$(cat "$RESP_FILE" 2>/dev/null || true)"
  rm -f "$RESP_FILE"

  if [[ "$HTTP_CODE" != "200" ]]; then
    ERR_MSG="$(echo "$RESPONSE" | jq -r '.error // empty' 2>/dev/null || true)"
    REASON="Agent returned HTTP ${HTTP_CODE}${ERR_MSG:+: ${ERR_MSG}}"
    log "Evaluate (final=${FINAL}): ${REASON}"
    if [[ "$HTTP_CODE" =~ ^4[0-9][0-9]$ || "$FINAL" == "true" ]]; then
      DECISION="discard"
      break
    fi
    sleep "$POLL_INTERVAL"
    continue
  fi

  DECISION="$(echo "$RESPONSE" | jq -r '.decision // "discard"')"
  WINNER="$(echo "$RESPONSE" | jq -r '.winner // "none"')"
  LIFT="$(echo "$RESPONSE" | jq -r '.lift // 0')"
  ZSCORE="$(echo "$RESPONSE" | jq -r '.zScore // 0')"
  REASON="$(echo "$RESPONSE" | jq -r '.reason // ""' | tr '\r\n' ' ')"

  log "Evaluate (final=${FINAL}): decision=${DECISION} winner=${WINNER} lift=${LIFT} z=${ZSCORE} (${REASON})"

  if [[ "$DECISION" == "promote_candidate" || "$DECISION" == "discard" || "$FINAL" == "true" ]]; then
    break
  fi
  sleep "$POLL_INTERVAL"
done

# 4. Act on experiment verdict.
if [[ "$DECISION" == "promote_candidate" ]]; then
  log "Experiment WINNER: ${CANDIDATE_VARIANT} (${CANDIDATE_IMAGE}) — lift=${LIFT}, z=${ZSCORE}"
  if [[ "$AUTO_MERGE" == "true" ]]; then
    : "${GITHUB_TOKEN:?GITHUB_TOKEN is required when AUTO_MERGE=true}"
    TMP_GITOPS="$(mktemp -d)"
    gh auth setup-git
    gh repo clone "$GITOPS_REPO" "$TMP_GITOPS" -- --depth 1
    (
      cd "$TMP_GITOPS"
      BRANCH="experiment-promote-${CANDIDATE_VARIANT}-$(date +%s)"
      git checkout -b "$BRANCH"
      FILE="workloads/quarkus-rollouts-demo/base/rollout.yaml"
      sed -E "s|^([[:space:]]*)image: .*$|\1image: ${CANDIDATE_IMAGE}|" "$FILE" > "${FILE}.tmp"
      mv "${FILE}.tmp" "$FILE"
      git config user.name "dark-factory-ci"
      git config user.email "dark-factory-ci@users.noreply.github.com"
      git add "$FILE"
      git commit -m "experiment: promote winning variant ${CANDIDATE_VARIANT} (${CANDIDATE_IMAGE})"
      git push -u origin "$BRANCH"
      PR_URL="$(gh pr create --repo "$GITOPS_REPO" \
        --title "Promote experiment winner: ${CANDIDATE_VARIANT}" \
        --body "Automated GitOps promotion after Argo Rollouts Experiment \`${EXPERIMENT_NAME}\` proved statistically significant lift.

- **Winner:** \`${CANDIDATE_VARIANT}\` (\`${CANDIDATE_IMAGE}\`)
- **Lift:** \`${LIFT}\` (z-score \`${ZSCORE}\`)
- **Reason:** ${REASON}")"
      gh pr merge "$PR_URL" --repo "$GITOPS_REPO" --squash --delete-branch
    )
    rm -rf "$TMP_GITOPS"
  fi
  exit 0
fi

log "Experiment DISCARDED candidate ${CANDIDATE_VARIANT}: ${REASON}. Production rollout untouched."
exit 0
