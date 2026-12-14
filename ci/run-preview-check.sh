#!/usr/bin/env bash
# CI Step 2 (TRUSTED VERIFICATION BOUNDARY): deploys an ephemeral preview
# environment comparing the currently promoted production image against the
# pre-built pr-<sha> candidate, executes warmup + synthetic funnel + sealed
# holdout scenarios over HTTP, calls kubernetes-agent POST /verify, and acts
# on the returned verdict.
#
# Security posture:
#   - Never executes untrusted PR code (no Maven, no JDK, no coding agent).
#   - Only container that mounts the sealed holdout bundle (read-only) and
#     holds the scoped dark-factory-ci ServiceAccount + GitHub token.
#   - Called identically by Argo Workflows (KubeCon EU) and OpenShift Pipelines
#     / Tekton (Red Hat Summit).
#
# Required environment variables:
#   REPO_URL            Application git repo URL (https://github.com/org/repo)
#   PR_NUMBER           Pull request number being verified
#   PR_BRANCH           Head branch of the pull request
#   COMMIT_SHA          Commit SHA of the PR head
#   GITHUB_TOKEN        Scoped GitHub token (contents:write, pull_requests:write, issues:write)
#
# Optional environment variables:
#   CANDIDATE_IMAGE     Pre-built candidate image ref (default: ${IMAGE_REPO}:pr-${COMMIT_SHA:0:12})
#   SPEC_FILE           Path to dark-factory-spec.yaml (if absent, fetched read-only via GitHub API)
#   ATTEMPT             Current repair attempt count (default: read from PR labels or 0)
#   REPAIR_BUDGET       Max automated repair attempts before stopping (default: 3)
#   AGENT_URL           kubernetes-agent base URL (default: http://kubernetes-agent.openshift-gitops.svc.cluster.local:8080)
#   GITOPS_REPO         GitOps repo slug for manifest PRs (default: cloud-native-dark-factory/dark-factory-gitops)
#   PROD_NAMESPACE      Namespace holding the production Rollout (default: quarkus-demo)
#   PROD_ROLLOUT        Name of the production Rollout (default: quarkus-demo)
#   IMAGE_REPO          Target OCI image repo (default: ghcr.io/cloud-native-dark-factory/dark-factory-dashboard)
#   HOLDOUT_FILE        Path to sealed holdout JSON bundle mounted outside the app repo
#   AUTO_MERGE          Set to "true" to auto-merge verified PRs and GitOps updates (default: false)
#   WARMUP_REQUESTS     Number of warmup HTTP requests per service (default: 10)
#   FUNNEL_ITERATIONS   Synthetic signup funnel iterations per service (default: 45)
#   KEEP_PREVIEW        Set to "true" to skip preview namespace cleanup on exit (default: false)

set -euo pipefail

: "${REPO_URL:?REPO_URL is required}"
: "${PR_NUMBER:?PR_NUMBER is required}"
: "${PR_BRANCH:?PR_BRANCH is required}"
: "${COMMIT_SHA:?COMMIT_SHA is required}"
: "${GITHUB_TOKEN:?GITHUB_TOKEN is required}"

export GH_TOKEN="$GITHUB_TOKEN"

# Validate trusted inputs before interpolating into YAML manifests or sed expressions.
if [[ ! "$COMMIT_SHA" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
  echo "Invalid COMMIT_SHA: must be 7-40 hex characters" >&2
  exit 1
fi
if [[ ! "$PR_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "Invalid PR_NUMBER: must be numeric" >&2
  exit 1
fi

SHORT_SHA="${COMMIT_SHA:0:12}"
REPAIR_BUDGET="${REPAIR_BUDGET:-3}"
AGENT_URL="${AGENT_URL:-http://kubernetes-agent.openshift-gitops.svc.cluster.local:8080}"
GITOPS_REPO="${GITOPS_REPO:-cloud-native-dark-factory/dark-factory-gitops}"
PROD_NAMESPACE="${PROD_NAMESPACE:-quarkus-demo}"
PROD_ROLLOUT="${PROD_ROLLOUT:-quarkus-demo}"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/cloud-native-dark-factory/dark-factory-dashboard}"
if [[ ! "$IMAGE_REPO" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
  echo "Invalid IMAGE_REPO: contains disallowed characters" >&2
  exit 1
fi

# Always compute CANDIDATE_IMAGE deterministically in the trusted Step 2 pod —
# never trust an image reference written by Step 1's untrusted PR test container.
CANDIDATE_TAG="pr-${SHORT_SHA}"
CANDIDATE_IMAGE="${IMAGE_REPO}:${CANDIDATE_TAG}"
SPEC_FILE="${SPEC_FILE:-dark-factory-spec.yaml}"
HOLDOUT_FILE="${HOLDOUT_FILE:-/etc/dark-factory/holdout/holdout-scenarios.json}"
AUTO_MERGE="${AUTO_MERGE:-false}"
WARMUP_REQUESTS="${WARMUP_REQUESTS:-10}"
FUNNEL_ITERATIONS="${FUNNEL_ITERATIONS:-45}"
KEEP_PREVIEW="${KEEP_PREVIEW:-false}"

PREVIEW_NS="preview-pr-${PR_NUMBER}"
APP_REPO_SLUG="$(echo "$REPO_URL" | sed -E 's#https?://github.com/##; s#\.git$##')"
KUBECTL="${KUBECTL:-$(command -v oc || command -v kubectl)}"

log() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

cleanup() {
  if [[ "$KEEP_PREVIEW" != "true" ]]; then
    log "Cleaning up ephemeral preview namespace ${PREVIEW_NS}"
    "$KUBECTL" delete namespace "$PREVIEW_NS" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# Derive current attempt from PR labels (dark-factory/attempt-N) when ATTEMPT is unset.
if [[ -z "${ATTEMPT:-}" ]]; then
  ATTEMPT="$(gh pr view "$PR_NUMBER" --repo "$APP_REPO_SLUG" --json labels \
    --jq '[.labels[].name | select(startswith("dark-factory/attempt-")) | ltrimstr("dark-factory/attempt-") | tonumber] | max // 0' 2>/dev/null || echo 0)"
fi
log "Starting trusted preview verification for ${APP_REPO_SLUG}#${PR_NUMBER} (${PR_BRANCH}@${SHORT_SHA}, attempt ${ATTEMPT}/${REPAIR_BUDGET})"

# 1. Read the currently promoted production image from the live Rollout (never assume main is healthy).
log "Step 1/5: Reading currently promoted baseline image from Rollout/${PROD_ROLLOUT} in ${PROD_NAMESPACE}"
STABLE_HASH="$("$KUBECTL" get rollout "$PROD_ROLLOUT" -n "$PROD_NAMESPACE" -o jsonpath='{.status.stableRS}' 2>/dev/null || true)"
BASELINE_IMAGE=""
if [[ -n "$STABLE_HASH" ]]; then
  BASELINE_IMAGE="$("$KUBECTL" get rs -n "$PROD_NAMESPACE" -l "rollouts-pod-template-hash=${STABLE_HASH}" \
    -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || true)"
fi
if [[ -z "$BASELINE_IMAGE" ]]; then
  BASELINE_IMAGE="$("$KUBECTL" get rollout "$PROD_ROLLOUT" -n "$PROD_NAMESPACE" \
    -o jsonpath='{.spec.template.spec.containers[0].image}')"
fi
log "Baseline image:  ${BASELINE_IMAGE}"
log "Candidate image: ${CANDIDATE_IMAGE}"

# 2. Deploy baseline + candidate + 5s PodMonitor into ephemeral namespace.
log "Step 2/5: Deploying ephemeral preview environment in namespace ${PREVIEW_NS}"
"$KUBECTL" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${PREVIEW_NS}
  labels:
    dark-factory.io/preview: "true"
    dark-factory.io/pr: "${PR_NUMBER}"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: preview-baseline
  namespace: ${PREVIEW_NS}
  labels:
    app: dark-factory-preview
    role: stable
spec:
  replicas: 1
  selector:
    matchLabels:
      app: dark-factory-preview
      role: stable
  template:
    metadata:
      labels:
        app: dark-factory-preview
        role: stable
    spec:
      automountServiceAccountToken: false
      containers:
        - name: app
          image: ${BASELINE_IMAGE}
          imagePullPolicy: Always
          ports:
            - name: http
              containerPort: 8080
          env:
            - name: LOAD_GENERATOR_ENABLED
              value: "false"
          readinessProbe:
            httpGet:
              path: /q/health/ready
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: preview-baseline
  namespace: ${PREVIEW_NS}
spec:
  selector:
    app: dark-factory-preview
    role: stable
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: preview-candidate
  namespace: ${PREVIEW_NS}
  labels:
    app: dark-factory-preview
    role: canary
spec:
  replicas: 1
  selector:
    matchLabels:
      app: dark-factory-preview
      role: canary
  template:
    metadata:
      labels:
        app: dark-factory-preview
        role: canary
    spec:
      automountServiceAccountToken: false
      containers:
        - name: app
          image: ${CANDIDATE_IMAGE}
          imagePullPolicy: Always
          ports:
            - name: http
              containerPort: 8080
          env:
            - name: LOAD_GENERATOR_ENABLED
              value: "false"
          readinessProbe:
            httpGet:
              path: /q/health/ready
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: preview-candidate
  namespace: ${PREVIEW_NS}
spec:
  selector:
    app: dark-factory-preview
    role: canary
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: preview-pods
  namespace: ${PREVIEW_NS}
  labels:
    app: dark-factory-preview
spec:
  selector:
    matchLabels:
      app: dark-factory-preview
  podMetricsEndpoints:
    - port: http
      path: /q/metrics
      interval: 5s
      scrapeTimeout: 4s
      relabelings:
        - sourceLabels: [__meta_kubernetes_pod_label_role]
          targetLabel: role
        - sourceLabels: [__meta_kubernetes_pod_label_variant]
          targetLabel: variant
EOF

"$KUBECTL" rollout status deployment/preview-baseline -n "$PREVIEW_NS" --timeout=120s
"$KUBECTL" rollout status deployment/preview-candidate -n "$PREVIEW_NS" --timeout=120s

BASELINE_URL="http://preview-baseline.${PREVIEW_NS}.svc.cluster.local"
CANDIDATE_URL="http://preview-candidate.${PREVIEW_NS}.svc.cluster.local"

# 3. Warmup + synthetic signup funnel + sealed holdout scenario bundle.
log "Step 3/5: Running warmup (${WARMUP_REQUESTS}), funnel traffic (${FUNNEL_ITERATIONS}), and sealed holdouts"
for svc in "$BASELINE_URL" "$CANDIDATE_URL"; do
  for _ in $(seq 1 "$WARMUP_REQUESTS"); do
    curl -sf "${svc}/q/health" >/dev/null || true
    curl -sf "${svc}/" >/dev/null || true
  done
  for i in $(seq 1 "$FUNNEL_ITERATIONS"); do
    resp="$(curl -sf -X POST "${svc}/api/signup/start" \
      -H 'Content-Type: application/json' \
      -d "{\"email\":\"synthetic-${i}@example.test\",\"plan\":\"developer-trial\"}" || true)"
    sid="$(echo "$resp" | jq -r '.sessionId // empty' 2>/dev/null || true)"
    # ~45% realistic conversion on healthy baseline funnel
    if [[ -n "$sid" && $((i % 20)) -lt 9 ]]; then
      curl -sf -X POST "${svc}/api/signup/complete" \
        -H 'Content-Type: application/json' \
        -d "{\"sessionId\":\"${sid}\",\"email\":\"synthetic-${i}@example.test\",\"plan\":\"developer-trial\"}" >/dev/null || true
    fi
  done
done

HOLDOUT_SUMMARY=""
REDACTED_LITERALS_JSON="[]"
if [[ -f "$HOLDOUT_FILE" ]]; then
  REDACTED_LITERALS_JSON="$(jq -c '.redactedLiterals // []' "$HOLDOUT_FILE")"
  total_cases="$(jq '.cases | length' "$HOLDOUT_FILE")"
  passed_cases=0
  failed_invariants=()
  for idx in $(seq 0 $((total_cases - 1))); do
    inv="$(jq -r ".cases[$idx].invariant" "$HOLDOUT_FILE")"
    email="$(jq -r ".cases[$idx].email" "$HOLDOUT_FILE")"
    plan="$(jq -r ".cases[$idx].plan" "$HOLDOUT_FILE")"
    start_resp="$(curl -sf -X POST "${CANDIDATE_URL}/api/signup/start" \
      -H 'Content-Type: application/json' \
      -d "$(jq -nc --arg e "$email" --arg p "$plan" '{email:$e,plan:$p}')" || true)"
    sid="$(echo "$start_resp" | jq -r '.sessionId // empty' 2>/dev/null || true)"
    if [[ -n "$sid" ]]; then
      comp_resp="$(curl -sf -X POST "${CANDIDATE_URL}/api/signup/complete" \
        -H 'Content-Type: application/json' \
        -d "$(jq -nc --arg s "$sid" --arg e "$email" --arg p "$plan" '{sessionId:$s,email:$e,plan:$p}')" || true)"
      confirmed="$(echo "$comp_resp" | jq -r '.confirmed // false' 2>/dev/null || echo false)"
    else
      confirmed="false"
    fi
    if [[ "$confirmed" == "true" ]]; then
      passed_cases=$((passed_cases + 1))
    else
      failed_invariants+=("$inv")
    fi
  done
  if (( passed_cases == total_cases )); then
    HOLDOUT_SUMMARY="Holdout verification passed (${passed_cases}/${total_cases} signup invariants satisfied)."
  else
    uniq_failed="$(printf '%s\n' "${failed_invariants[@]}" | sort -u | paste -sd ',' -)"
    HOLDOUT_SUMMARY="Holdout verification failed (${passed_cases}/${total_cases} passed; violated invariants: ${uniq_failed})."
  fi
  log "$HOLDOUT_SUMMARY"
fi

# Give Prometheus User Workload Monitoring 2 scrape intervals (10s) to ingest counters.
sleep 10

# 4. Call kubernetes-agent POST /verify (handles bounded gather_more_evidence re-polls internally).
log "Step 4/5: Calling ${AGENT_URL}/verify"
SPEC_YAML=""
if [[ -f "$SPEC_FILE" ]]; then
  SPEC_YAML="$(cat "$SPEC_FILE")"
else
  # Read dark-factory-spec.yaml directly from GitHub API without executing PR code.
  SPEC_YAML="$(gh api "repos/${APP_REPO_SLUG}/contents/dark-factory-spec.yaml?ref=${COMMIT_SHA}" \
    -H "Accept: application/vnd.github.raw+json" 2>/dev/null || true)"
fi

VERIFY_PAYLOAD="$(jq -nc \
  --arg ns "$PREVIEW_NS" \
  --arg baseSel "role=stable" \
  --arg candSel "role=canary" \
  --arg spec "$SPEC_YAML" \
  --arg holdout "$HOLDOUT_SUMMARY" \
  --argjson redacted "$REDACTED_LITERALS_JSON" \
  --arg repo "$REPO_URL" \
  --arg branch "$PR_BRANCH" \
  --argjson attempt "$ATTEMPT" \
  --argjson budget "$REPAIR_BUDGET" \
  '{
    namespace: $ns,
    baselineSelector: $baseSel,
    candidateSelector: $candSel,
    specYaml: $spec,
    holdoutSummary: $holdout,
    redactedLiterals: $redacted,
    repoUrl: $repo,
    prBranch: $branch,
    attempt: $attempt,
    repairBudget: $budget,
    maxPolls: 3,
    pollIntervalSeconds: 15,
    triggerRemediation: true
  }')"

VERIFY_RESPONSE="$(curl -sf -X POST "${AGENT_URL}/verify" \
  -H 'Content-Type: application/json' \
  -d "$VERIFY_PAYLOAD")"

ACTION="$(echo "$VERIFY_RESPONSE" | jq -r '.action // "stop"')"
PROMOTE="$(echo "$VERIFY_RESPONSE" | jq -r '.promote // false')"
CONFIDENCE="$(echo "$VERIFY_RESPONSE" | jq -r '.confidence // 0')"
ROOT_CAUSE="$(echo "$VERIFY_RESPONSE" | jq -r '.rootCause // "unknown"')"
ANALYSIS="$(echo "$VERIFY_RESPONSE" | jq -r '.analysis // ""')"
REMEDIATION_TRIGGERED="$(echo "$VERIFY_RESPONSE" | jq -r '.remediationTriggered // false')"

log "Step 5/5: Verdict action=${ACTION} promote=${PROMOTE} confidence=${CONFIDENCE} remediationTriggered=${REMEDIATION_TRIGGERED}"
log "Root cause: ${ROOT_CAUSE}"

case "$ACTION" in
  promote)
    log "Preview verification passed."
    if [[ "$AUTO_MERGE" == "true" ]]; then
      log "Enabling auto-merge on ${APP_REPO_SLUG}#${PR_NUMBER}"
      gh pr merge "$PR_NUMBER" --repo "$APP_REPO_SLUG" --auto --squash

      log "Opening GitOps rollout update PR in ${GITOPS_REPO} for ${CANDIDATE_IMAGE}"
      TMP_GITOPS="$(mktemp -d)"
      gh auth setup-git
      gh repo clone "$GITOPS_REPO" "$TMP_GITOPS" -- --depth 1
      (
        cd "$TMP_GITOPS"
        GITOPS_BRANCH="deploy-pr-${PR_NUMBER}-${SHORT_SHA}"
        git checkout -b "$GITOPS_BRANCH"
        FILE="workloads/quarkus-rollouts-demo/base/rollout.yaml"
        sed -E "s|^([[:space:]]*)image: .*$|\1image: ${CANDIDATE_IMAGE}|" "$FILE" > "${FILE}.tmp"
        mv "${FILE}.tmp" "$FILE"
        git config user.name "dark-factory-ci"
        git config user.email "dark-factory-ci@users.noreply.github.com"
        git add "$FILE"
        git commit -m "deploy: promote verified PR #${PR_NUMBER} (${CANDIDATE_TAG})

Dark-Factory-Attempt: ${ATTEMPT}"
        git push -u origin "$GITOPS_BRANCH"
        GITOPS_PR="$(gh pr create --repo "$GITOPS_REPO" \
          --title "Deploy verified PR #${PR_NUMBER} (${CANDIDATE_TAG})" \
          --body "Automated GitOps update after preview + holdout verification passed (confidence ${CONFIDENCE}%).")"
        gh pr merge "$GITOPS_PR" --repo "$GITOPS_REPO" --squash --delete-branch
      )
      rm -rf "$TMP_GITOPS"
    fi
    exit 0
    ;;

  gather_more_evidence)
    log "Verification remained inconclusive after maxPolls (gather_more_evidence); failing check without opening escalation issue"
    gh pr comment "$PR_NUMBER" --repo "$APP_REPO_SLUG" --body "Dark Factory preview verification returned **gather_more_evidence** after bounded re-polls (promotion blocked; re-run CI once preview traffic is steady).

- **Holdouts:** ${HOLDOUT_SUMMARY:-n/a}" || true
    exit 1
    ;;

  repair)
    NEXT_ATTEMPT=$((ATTEMPT + 1))
    NEXT_LABEL="dark-factory/attempt-${NEXT_ATTEMPT}"
    log "Verification requested repair (attempt ${NEXT_ATTEMPT}/${REPAIR_BUDGET}); labelling PR with ${NEXT_LABEL}"
    gh label create "$NEXT_LABEL" --repo "$APP_REPO_SLUG" --color "fbca04" --description "Automated repair attempt ${NEXT_ATTEMPT}" >/dev/null 2>&1 || true
    gh pr edit "$PR_NUMBER" --repo "$APP_REPO_SLUG" --add-label "$NEXT_LABEL" || true
    gh pr comment "$PR_NUMBER" --repo "$APP_REPO_SLUG" --body "Dark Factory preview verification routed **repair** (attempt ${NEXT_ATTEMPT}/${REPAIR_BUDGET}, remediation delegated: ${REMEDIATION_TRIGGERED}).

- **Root cause:** ${ROOT_CAUSE}
- **Holdouts:** ${HOLDOUT_SUMMARY:-n/a}" || true
    exit 1
    ;;

  *)
    log "Verification halted with action=${ACTION}; opening escalation issue"
    gh issue create --repo "$APP_REPO_SLUG" \
      --title "Escalation: PR #${PR_NUMBER} verification stopped (${ACTION})" \
      --body "Automated dark-factory verification halted for PR #${PR_NUMBER} (\`${PR_BRANCH}\` @ \`${SHORT_SHA}\`, attempt ${ATTEMPT}/${REPAIR_BUDGET}).

- **Action:** \`${ACTION}\`
- **Root cause:** ${ROOT_CAUSE}
- **Holdouts:** ${HOLDOUT_SUMMARY:-n/a}

### Analysis
${ANALYSIS}" || true
    exit 1
    ;;
esac
