#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP1077: GKE Pipeline using Cloud Build (Updated Gitea Edition) ==="

# 1. Detect project, zone, region, and git-server IP
PROJECT_ID=$(gcloud config get-value project)
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')

ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute instances list --filter="name=git-server" --format="value(zone)" 2>/dev/null | head -n 1 || true)
fi
if [[ -z "$ZONE" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " ZONE
fi
REGION="${ZONE%-*}"

GIT_SERVER_IP=$(gcloud compute instances describe git-server --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)

echo "Project: $PROJECT_ID ($PROJECT_NUMBER)"
echo "Region:  $REGION | Zone: $ZONE | git-server IP: ${GIT_SERVER_IP:-not-found}"

gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# Task 1: Enable APIs, create Artifact Registry repo, and create GKE cluster
echo "[1/6] Enabling required APIs..."
gcloud services enable \
  container.googleapis.com \
  cloudbuild.googleapis.com \
  secretmanager.googleapis.com \
  containeranalysis.googleapis.com \
  artifactregistry.googleapis.com \
  --quiet 2>/dev/null || echo "APIs already enabled or managed by lab, continuing..."

echo "[2/6] Creating Artifact Registry repository (my-repository)..."
if ! gcloud artifacts repositories describe my-repository --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create my-repository \
    --repository-format=docker \
    --location="$REGION" \
    --description="Docker repository for GSP1077" \
    --quiet
else
  echo "Repository my-repository already exists, skipping."
fi

echo "[3/6] Creating GKE cluster (hello-cloudbuild)..."
if ! gcloud container clusters describe hello-cloudbuild --zone="$ZONE" &>/dev/null; then
  gcloud container clusters create hello-cloudbuild \
    --num-nodes 1 \
    --zone="$ZONE" \
    --quiet
else
  echo "Cluster hello-cloudbuild already exists, skipping."
fi

# Grant Cloud Build & Compute default SAs permissions for GKE and Secret Manager
for SA in "${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com" "${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" \
    --role="roles/container.developer" --quiet >/dev/null 2>&1 || true
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" \
    --role="roles/secretmanager.secretAccessor" --quiet >/dev/null 2>&1 || true
done

# Task 2 & 3: Download sample code and build initial container image
echo "[4/6] Downloading sample code and building container image with Cloud Build..."
mkdir -p "$HOME/hello-cloudbuild-app"
gcloud storage cp -r gs://spls/gsp1077/gke-gitops-tutorial-cloudbuild/* "$HOME/hello-cloudbuild-app/"
cd "$HOME/hello-cloudbuild-app"

# Configure git identity if unset
git config --global user.email "$(gcloud config get-value account)"
git config --global user.name "student"
if [[ ! -d .git ]]; then
  git init -b master
  git add .
  git commit -m "Initial commit"
fi

COMMIT_ID=$(git rev-parse --short=7 HEAD)
gcloud builds submit \
  --tag="${REGION}-docker.pkg.dev/${PROJECT_ID}/my-repository/hello-cloudbuild:${COMMIT_ID}" .

# Task 4 & 5: Generate SSH key and store in Secret Manager as ssh_key_secret
echo "[5/6] Creating SSH key and storing ssh_key_secret in Secret Manager..."
mkdir -p "$HOME/workingdir"
if [[ ! -f "$HOME/workingdir/id_rsa" ]]; then
  ssh-keygen -t rsa -b 4096 -N '' -f "$HOME/workingdir/id_rsa" -C "$(gcloud config get-value account)"
fi

if ! gcloud secrets describe ssh_key_secret &>/dev/null; then
  gcloud secrets create ssh_key_secret --data-file="$HOME/workingdir/id_rsa" --quiet
else
  gcloud secrets versions add ssh_key_secret --data-file="$HOME/workingdir/id_rsa" --quiet
fi

echo ""
echo "=================================================================="
echo "Checkpoints 1, 2, and 4 are ready to verify!"
echo "If your lab requires adding the SSH public key to Gitea:"
echo "  Gitea URL: http://${GIT_SERVER_IP:-<GIT_SERVER_IP>}:3000"
echo "  Public key ($HOME/workingdir/id_rsa.pub):"
echo "------------------------------------------------------------------"
cat "$HOME/workingdir/id_rsa.pub"
echo "------------------------------------------------------------------"
echo "Once you have added the key in Gitea (if needed), run the CI/CD"
echo "cloudbuild.yaml & cloudbuild-delivery.yaml submits from the lab."
echo "=================================================================="
