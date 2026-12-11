#!/usr/bin/env bash
# =============================================================================
#  GSP318 — Deploy Kubernetes Applications on Google Cloud: Challenge Lab
# =============================================================================
set -euo pipefail

# 1. Auto-detect Project, Zone, and Region
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null)}"
REGION="${REGION:-${ZONE%-*}}"

if [[ -z "$PROJECT_ID" || -z "$ZONE" ]]; then
  echo "ERROR: Could not detect PROJECT_ID or ZONE. Run this inside the lab's Cloud Shell."
  exit 1
fi

echo "==> Project: $PROJECT_ID | Zone: $ZONE | Region: $REGION"

# 2. Collect dynamic Challenge Lab values (or pass via env vars)
REPO_NAME="${REPO_NAME:-}"
IMAGE_NAME="${IMAGE_NAME:-}"
TAG="${TAG:-}"

[[ -z "$REPO_NAME"  ]] && read -rp "Enter Artifact Registry Repository Name: " REPO_NAME
[[ -z "$IMAGE_NAME" ]] && read -rp "Enter Docker Image Name: " IMAGE_NAME
[[ -z "$TAG"        ]] && read -rp "Enter Docker Image Tag (e.g. v0.0.1): " TAG

FULL_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}/${IMAGE_NAME}:${TAG}"

# -----------------------------------------------------------------------------
# Task 1: Download source, create Dockerfile, build image
# -----------------------------------------------------------------------------
echo "==> Task 1: Setting up marking scripts and building Docker image..."
cd "$HOME"
source <(gcloud storage cat gs://spls/gsp318/script.sh) || true

gcloud storage cp gs://spls/gsp318/valkyrie-app.tgz .
tar -xzf valkyrie-app.tgz
cd "$HOME/valkyrie-app"

cat << 'EOF' > Dockerfile
FROM golang:1.10
WORKDIR /go/src/app
COPY source .
RUN go install -v
ENTRYPOINT ["app","-single=true","-port=8080"]
EOF

docker build -t "${IMAGE_NAME}:${TAG}" .

if [[ -x "$HOME/marking/step1_v2.sh" ]]; then
  bash "$HOME/marking/step1_v2.sh"
fi

# -----------------------------------------------------------------------------
# Task 2: Test the created Docker image locally
# -----------------------------------------------------------------------------
echo "==> Task 2: Running container on port 8080..."
docker run -d -p 8080:8080 "${IMAGE_NAME}:${TAG}"
sleep 5

if [[ -x "$HOME/marking/step2_v2.sh" ]]; then
  bash "$HOME/marking/step2_v2.sh"
fi

# -----------------------------------------------------------------------------
# Task 3: Create Artifact Registry repo, tag, and push image
# -----------------------------------------------------------------------------
echo "==> Task 3: Pushing image to Artifact Registry..."
gcloud artifacts repositories create "$REPO_NAME" \
  --repository-format=docker \
  --location="$REGION" \
  --description="GSP318 Docker repository" 2>/dev/null || true

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

docker tag "${IMAGE_NAME}:${TAG}" "$FULL_IMAGE"
docker push "$FULL_IMAGE"

# -----------------------------------------------------------------------------
# Task 4: Deploy and expose on GKE (valkyrie-dev)
# -----------------------------------------------------------------------------
echo "==> Task 4: Deploying to Kubernetes cluster 'valkyrie-dev'..."
gcloud container clusters get-credentials valkyrie-dev --zone "$ZONE"

sed -i "s#IMAGE_HERE#${FULL_IMAGE}#g" k8s/deployment.yaml

kubectl apply -f k8s/deployment.yaml
kubectl apply -f k8s/service.yaml

echo "==> Waiting for deployment rollout..."
kubectl rollout status deployment/valkyrie-dev --timeout=180s

echo ""
echo "==================================================================="
echo " GSP318 Complete! Click 'Check my progress' on all tasks."
echo " Image pushed: $FULL_IMAGE"
echo "==================================================================="
