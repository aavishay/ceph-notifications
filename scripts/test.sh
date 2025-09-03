#!/usr/bin/env bash
# ceph-notifications/scripts/test.sh
#
# End-to-end helper script to:
#  1. (Optionally) deploy Rook-Ceph into a Kubernetes cluster (Minikube recommended)
#  2. Create a Ceph Object Store + user
#  3. Build & load the Go receiver image
#  4. Deploy the receiver Deployment/Service
#  5. Create an S3 bucket
#  6. Configure a topic + notification (via radosgw-admin in toolbox)
#  7. Upload & delete a test object and watch receiver logs
#
# Prerequisites:
#   - bash, curl, awk, grep, sed, base64
#   - kubectl (context pointing at your test cluster)
#   - docker (or nerdctl) if building image locally
#   - aws CLI (v2) configured (we'll make a temporary profile)
#   - Minikube (optional but recommended)
#
# Usage:
#   ./scripts/test.sh all
#   ./scripts/test.sh build-image
#   ./scripts/test.sh deploy-receiver
#   ./scripts/test.sh create-bucket
#   ./scripts/test.sh create-topic
#   ./scripts/test.sh test-events
#   ./scripts/test.sh logs
#   ./scripts/test.sh cleanup
#
# Environment overrides:
#   ROOK_VERSION=v1.14.9
#   ROOK_NS=rook-ceph
#   RECEIVER_NS=default
#   RECEIVER_IMAGE=ceph-notifications:local
#   BUCKET_NAME=notif-bucket
#   S3_ENDPOINT= # If blank, script will port-forward RGW and set automatically
#   AWS_PROFILE=rooktest
#   REQUIRE_AUTH_TOKEN=   # If set, topic will send X-Auth-Token header (manual extra step needed)
#   SKIP_ROOK=0           # Set to 1 to skip Rook deployment (assumes already running)
#   SKIP_BUILD=0          # Set to 1 to skip image build
#
set -euo pipefail

# -----------------------------
# Config / Defaults
# -----------------------------
ROOK_VERSION="${ROOK_VERSION:-v1.14.9}"
ROOK_NS="${ROOK_NS:-rook-ceph}"
RECEIVER_NS="${RECEIVER_NS:-default}"
RECEIVER_IMAGE="${RECEIVER_IMAGE:-ceph-notifications:local}"
BUCKET_NAME="${BUCKET_NAME:-notif-bucket}"
AWS_PROFILE="${AWS_PROFILE:-rooktest}"
AWS_REGION="${AWS_REGION:-us-east-1}"
S3_ENDPOINT="${S3_ENDPOINT:-}"
REQUIRE_AUTH_TOKEN="${REQUIRE_AUTH_TOKEN:-}"
SKIP_ROOK="${SKIP_ROOK:-0}"
SKIP_BUILD="${SKIP_BUILD:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Colors
c_reset=$'\033[0m'
c_green=$'\033[32m'
c_yellow=$'\033[33m'
c_red=$'\033[31m'
c_blue=$'\033[34m'

log() { echo "${c_blue}[INFO]${c_reset} $*"; }
warn() { echo "${c_yellow}[WARN]${c_reset} $*"; }
err() { echo "${c_red}[ERR ]${c_reset} $*" >&2; }
ok() { echo "${c_green}[ OK ]${c_reset} $*"; }

need() {
  command -v "$1" >/dev/null 2>&1 || {
    err "Missing required command: $1"
    exit 1
  }
}

# -----------------------------
# Requirements check
# -----------------------------
check_requirements() {
  for bin in kubectl aws docker; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      err "Required tool '$bin' not found on PATH."
      exit 1
    fi
  done
}

# -----------------------------
# Step: Deploy Rook-Ceph
# -----------------------------
deploy_rook() {
  if [[ "$SKIP_ROOK" == "1" ]]; then
    warn "Skipping Rook deployment (SKIP_ROOK=1)."
    return
  fi

  if kubectl get ns "${ROOK_NS}" >/dev/null 2>&1; then
    warn "Namespace ${ROOK_NS} already exists - assuming Rook is installed."
    return
  fi

  log "Cloning rook repo (version ${ROOK_VERSION})..."
  tmpdir="$(mktemp -d)"
  git clone --depth 1 --branch "${ROOK_VERSION}" https://github.com/rook/rook.git "${tmpdir}/rook"

  pushd "${tmpdir}/rook/deploy/examples" >/dev/null

  log "Applying CRDs, common, operator..."
  kubectl apply -f crds.yaml -f common.yaml -f operator.yaml

  log "Creating test cluster (minikube-compatible config)..."
  # Use our custom cluster config that disables CSI drivers to avoid RBD kernel module issues
  if [[ -f "${REPO_ROOT}/deploy/cluster-minikube.yaml" ]]; then
    kubectl apply -f "${REPO_ROOT}/deploy/cluster-minikube.yaml"
  else
    # Fallback to standard cluster-test.yaml
    kubectl apply -f cluster-test.yaml
  fi

  log "Waiting for CephCluster to reach HEALTH_OK (timeout 600s)..."
  local start_ts
  start_ts=$(date +%s)
  while true; do
    status=$(kubectl -n "${ROOK_NS}" get cephcluster -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "")
    health=$(kubectl -n "${ROOK_NS}" get cephcluster -o jsonpath='{.items[0].status.ceph.health}' 2>/dev/null || echo "")
    if [[ "$status" == "Ready" && "$health" == "HEALTH_OK" ]]; then
      ok "Ceph cluster is Ready / HEALTH_OK"
      break
    fi
    if (($(date +%s) - start_ts > 600)); then
      err "Timeout waiting for Ceph cluster readiness."
      exit 1
    fi
    sleep 10
  done

  log "Applying object store & user..."
  kubectl apply -f object-store.yaml
  kubectl apply -f object-store-user.yaml

  log "Deploying toolbox..."
  kubectl apply -f toolbox.yaml

  popd >/dev/null

  log "Waiting for RGW service..."
  kubectl -n "${ROOK_NS}" wait --for=condition=available deploy/rook-ceph-rgw-my-store --timeout=300s

  ok "Rook-Ceph deployed."
}

# -----------------------------
# Step: Port forward S3 endpoint (if needed)
# -----------------------------
ensure_s3_endpoint() {
  if [[ -n "$S3_ENDPOINT" ]]; then
    log "Using provided S3_ENDPOINT=$S3_ENDPOINT"
    return
  fi
  log "Establishing port-forward to RGW (background)..."
  # kill previous if any
  pkill -f "kubectl.*port-forward.*8080:80.*rook-ceph-rgw-my-store" 2>/dev/null || true

  kubectl -n "${ROOK_NS}" port-forward svc/rook-ceph-rgw-my-store 8080:80 >/dev/null 2>&1 &
  pf_pid=$!
  disown "$pf_pid"
  sleep 2
  if ! kill -0 "$pf_pid" 2>/dev/null; then
    err "Port-forward failed."
    exit 1
  fi
  S3_ENDPOINT="http://127.0.0.1:8080"
  export S3_ENDPOINT
  ok "S3 endpoint: $S3_ENDPOINT (pf pid=$pf_pid)"
}

# -----------------------------
# Step: Extract S3 credentials & configure AWS profile
# -----------------------------
configure_aws_profile() {
  log "Retrieving S3 credentials for user 'my-user'..."
  secret="rook-ceph-object-user-my-store-my-user"
  if ! kubectl -n "${ROOK_NS}" get secret "$secret" >/dev/null 2>&1; then
    err "Secret $secret not found. Did object-store-user.yaml apply?"
    exit 1
  fi
  ACCESS_KEY=$(kubectl -n "${ROOK_NS}" get secret "$secret" -o jsonpath='{.data.AccessKey}' | base64 -d)
  SECRET_KEY=$(kubectl -n "${ROOK_NS}" get secret "$secret" -o jsonpath='{.data.SecretKey}' | base64 -d)

  aws configure set aws_access_key_id "$ACCESS_KEY" --profile "$AWS_PROFILE"
  aws configure set aws_secret_access_key "$SECRET_KEY" --profile "$AWS_PROFILE"
  aws configure set region "$AWS_REGION" --profile "$AWS_PROFILE"
  aws configure set output json --profile "$AWS_PROFILE"

  ok "AWS profile '${AWS_PROFILE}' configured."
}

# -----------------------------
# Step: Build receiver image & load into cluster (Minikube)
# -----------------------------
build_image() {
  if [[ "$SKIP_BUILD" == "1" ]]; then
    warn "Skipping image build (SKIP_BUILD=1)."
    return
  fi
  log "Building receiver image: ${RECEIVER_IMAGE}"
  pushd "${REPO_ROOT}" >/dev/null
  docker build -t "${RECEIVER_IMAGE}" .
  popd >/dev/null

  # If using minikube docker-env, it's already present. Provide hint otherwise.
  log "If using minikube and not eval'd docker-env, run: minikube image load ${RECEIVER_IMAGE}"
  ok "Image build complete."
}

# -----------------------------
# Step: Deploy receiver manifests
# -----------------------------
deploy_receiver() {
  log "Deploying receiver (namespace ${RECEIVER_NS})..."
  kubectl get ns "${RECEIVER_NS}" >/dev/null 2>&1 || kubectl create ns "${RECEIVER_NS}"

  # Apply with env substitution for IMAGE
  IMAGE="${RECEIVER_IMAGE}" envsubst <"${REPO_ROOT}/deploy/receiver.yaml" | kubectl -n "${RECEIVER_NS}" apply -f -

  log "Waiting for receiver pod Ready..."
  kubectl -n "${RECEIVER_NS}" rollout status deploy/ceph-notify-receiver --timeout=180s
  ok "Receiver deployed."
}

# -----------------------------
# Step: Create bucket
# -----------------------------
create_bucket() {
  ensure_s3_endpoint
  configure_aws_profile
  log "Creating bucket ${BUCKET_NAME} (idempotent)..."
  if aws --profile "$AWS_PROFILE" --endpoint-url "$S3_ENDPOINT" s3 ls "s3://${BUCKET_NAME}" >/dev/null 2>&1; then
    warn "Bucket already exists."
  else
    aws --profile "$AWS_PROFILE" --endpoint-url "$S3_ENDPOINT" s3 mb "s3://${BUCKET_NAME}"
    ok "Bucket created."
  fi
}

# -----------------------------
# Step: Create topic & notification
# -----------------------------
create_topic_notification() {
  log "Ensuring toolbox pod is ready..."
  kubectl -n "${ROOK_NS}" wait --for=condition=ready pod -l app=rook-ceph-tools --timeout=180s

  endpoint_url="http://ceph-notify-receiver.${RECEIVER_NS}.svc.cluster.local:8080/notify"
  log "Creating topic 'notif-topic' -> ${endpoint_url}"

  param_auth=""
  if [[ -n "$REQUIRE_AUTH_TOKEN" ]]; then
    warn "REQUIRE_AUTH_TOKEN is set but RGW custom header injection via radosgw-admin is not native. You must enforce header externally (e.g., via reverse proxy). Skipping auth injection."
  fi

  kubectl -n "${ROOK_NS}" exec deploy/rook-ceph-tools -- \
    radosgw-admin topic create \
    --uid=my-user \
    --topic=notif-topic \
    --endpoint="${endpoint_url}" \
    --verify-ssl=false \
    --persistent=true || true

  log "Creating notification for bucket ${BUCKET_NAME} (OBJECT_CREATE,OBJECT_REMOVE)"
  kubectl -n "${ROOK_NS}" exec deploy/rook-ceph-tools -- \
    radosgw-admin notification create \
    --uid=my-user \
    --topic=notif-topic \
    --bucket="${BUCKET_NAME}" \
    --events=OBJECT_CREATE,OBJECT_REMOVE || true

  log "Listing topics:"
  kubectl -n "${ROOK_NS}" exec deploy/rook-ceph-tools -- radosgw-admin topic list --uid=my-user || true

  ok "Topic & notification configured."
}

# -----------------------------
# Step: Test events (upload & delete)
# -----------------------------
test_events() {
  ensure_s3_endpoint
  configure_aws_profile
  log "Uploading test object..."
  tmpf=$(mktemp)
  echo "ceph notify test $(date -Iseconds)" >"$tmpf"
  aws --profile "$AWS_PROFILE" --endpoint-url "$S3_ENDPOINT" s3 cp "$tmpf" "s3://${BUCKET_NAME}/test-object.txt"
  ok "Upload complete."

  sleep 2
  log "Deleting test object..."
  aws --profile "$AWS_PROFILE" --endpoint-url "$S3_ENDPOINT" s3 rm "s3://${BUCKET_NAME}/test-object.txt"
  ok "Delete complete."

  log "Fetching receiver logs (recent 100 lines):"
  kubectl -n "${RECEIVER_NS}" logs deploy/ceph-notify-receiver --tail=100
}

# -----------------------------
# Step: Tail logs continuously
# -----------------------------
tail_logs() {
  log "Tailing receiver logs..."
  kubectl -n "${RECEIVER_NS}" logs -f deploy/ceph-notify-receiver
}

# -----------------------------
# Step: Cleanup (receiver only or full)
# -----------------------------
cleanup() {
  warn "This will remove receiver deployment/service/configmap, NOT the Ceph cluster."
  read -r -p "Continue? [y/N] " ans
  if [[ "${ans,,}" != "y" ]]; then
    echo "Aborted."
    return
  fi
  kubectl -n "${RECEIVER_NS}" delete deploy/ceph-notify-receiver svc/ceph-notify-receiver configmap/ceph-notify-receiver-config serviceaccount/ceph-notify-receiver 2>/dev/null || true
  ok "Receiver resources removed."
}

# -----------------------------
# Composite: all
# -----------------------------
do_all() {
  check_requirements
  deploy_rook
  ensure_s3_endpoint
  configure_aws_profile
  build_image
  deploy_receiver
  create_bucket
  create_topic_notification
  test_events
  ok "All steps completed."
  echo
  echo "To continuously watch logs:"
  echo "  ./scripts/test.sh logs"
  echo
  echo "If you want to re-trigger events:"
  echo "  ./scripts/test.sh test-events"
}

# -----------------------------
# Main dispatch
# -----------------------------
cmd="${1:-help}"

case "$cmd" in
all) do_all ;;
deploy-rook) deploy_rook ;;
ensure-endpoint) ensure_s3_endpoint ;;
build-image) build_image ;;
deploy-receiver) deploy_receiver ;;
create-bucket) create_bucket ;;
create-topic) create_topic_notification ;;
test-events) test_events ;;
logs) tail_logs ;;
cleanup) cleanup ;;
help | --help | -h)
  cat <<EOF
Usage: $0 <command>

Commands:
  all               Run end-to-end workflow
  deploy-rook       Deploy Rook-Ceph (operator + cluster + store + user + toolbox)
  ensure-endpoint   Ensure S3 endpoint (port-forward if needed)
  build-image       Build receiver image
  deploy-receiver   Deploy receiver manifest
  create-bucket     Create S3 bucket
  create-topic      Create topic & notification
  test-events       Upload + delete test object and show logs
  logs              Tail receiver logs
  cleanup           Remove receiver Kubernetes resources

Environment variables (override defaults):
  ROOK_VERSION (default: ${ROOK_VERSION})
  ROOK_NS (default: ${ROOK_NS})
  RECEIVER_NS (default: ${RECEIVER_NS})
  RECEIVER_IMAGE (default: ${RECEIVER_IMAGE})
  BUCKET_NAME (default: ${BUCKET_NAME})
  AWS_PROFILE (default: ${AWS_PROFILE})
  AWS_REGION (default: ${AWS_REGION})
  S3_ENDPOINT (default: auto port-forward)
  SKIP_ROOK=0|1
  SKIP_BUILD=0|1
  REQUIRE_AUTH_TOKEN (optional)

Examples:
  ROOK_VERSION=v1.14.9 ./scripts/test.sh all
  SKIP_ROOK=1 ./scripts/test.sh all
  RECEIVER_IMAGE=ghcr.io/you/ceph-notifications:dev ./scripts/test.sh deploy-receiver

EOF
  ;;
*)
  err "Unknown command: $cmd"
  exit 1
  ;;
esac
