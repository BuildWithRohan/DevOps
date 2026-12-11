#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP1131: Artifact Registry: Qwik Start ==="

# 1. Detect or prompt for REGION
REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
if [[ -z "$REGION" || "$REGION" == "(unset)" ]]; then
  REGION=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)
fi
if [[ -z "$REGION" ]]; then
  read -rp "Enter your lab REGION (e.g., us-central1): " REGION
fi

PROJECT_ID=$(gcloud config get-value project)
echo "Project: $PROJECT_ID | Region: $REGION"

gcloud config set compute/region "$REGION" --quiet

# 2. Enable Artifact Registry API (skip if pre-enabled / restricted IAM)
echo "[1/5] Checking Artifact Registry API..."
gcloud services enable artifactregistry.googleapis.com --quiet 2>/dev/null || echo "API already enabled or managed by lab, continuing..."

# 3. Create private Docker repository
echo "[2/5] Creating Docker repository (example-docker-repo)..."
if ! gcloud artifacts repositories describe example-docker-repo --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create example-docker-repo \
    --repository-format=docker \
    --location="$REGION" \
    --description="Docker repository" \
    --quiet
else
  echo "Repository example-docker-repo already exists, skipping."
fi

# 4. Configure Docker authentication
echo "[3/5] Configuring Docker authentication..."
gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

# 5. Pull, tag, and push sample image
echo "[4/5] Pulling, tagging, and pushing sample-image:tag1..."
SOURCE_IMAGE="us-docker.pkg.dev/google-samples/containers/gke/hello-app:1.0"
TARGET_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/example-docker-repo/sample-image:tag1"

docker pull "$SOURCE_IMAGE"
docker tag "$SOURCE_IMAGE" "$TARGET_IMAGE"
docker push "$TARGET_IMAGE"

# 6. Pull image back from Artifact Registry
echo "[5/5] Pulling image from Artifact Registry..."
docker pull "$TARGET_IMAGE"

echo ""
echo "=== GSP1131 Complete! Verify your progress in the lab panel. ==="
