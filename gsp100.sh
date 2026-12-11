#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP100: Deploy an Application to Google Kubernetes Engine ==="

# 1. Detect or prompt for ZONE and derive REGION
ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " ZONE
fi
REGION="${ZONE%-*}"
PROJECT_ID=$(gcloud config get-value project)

echo "Project: $PROJECT_ID | Region: $REGION | Zone: $ZONE"

# Task 1: Set default compute region and zone
echo "[1/5] Setting default compute region and zone..."
gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# Task 2: Create GKE cluster
echo "[2/5] Creating GKE cluster (lab-cluster)..."
if ! gcloud container clusters describe lab-cluster --zone="$ZONE" &>/dev/null; then
  gcloud container clusters create --machine-type=e2-medium --zone="$ZONE" lab-cluster --quiet
else
  echo "Cluster lab-cluster already exists, skipping."
fi

# Task 3: Get authentication credentials
echo "[3/5] Fetching cluster credentials..."
gcloud container clusters get-credentials lab-cluster --zone="$ZONE" --quiet

# Task 4: Deploy hello-server and expose LoadBalancer service
echo "[4/5] Deploying hello-server and exposing LoadBalancer on port 8080..."
if ! kubectl get deployment hello-server &>/dev/null; then
  kubectl create deployment hello-server --image=gcr.io/google-samples/hello-app:1.0
fi

if ! kubectl get service hello-server &>/dev/null; then
  kubectl expose deployment hello-server --type=LoadBalancer --port 8080
fi

echo "Waiting for external IP to be assigned..."
for _ in {1..30}; do
  EXT_IP=$(kubectl get service hello-server -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  if [[ -n "$EXT_IP" ]]; then
    echo "Service is live at: http://${EXT_IP}:8080"
    break
  fi
  sleep 5
done

# Pause so you can verify Checkpoints 1-3 before deleting the cluster
echo ""
echo ">>> ACTION REQUIRED: Click 'Check my progress' for Tasks 1, 2, and 3 (75/100) in the lab panel."
read -rp ">>> Once those 3 are green, press ENTER to delete lab-cluster for Task 4 (100/100)... "

# Task 5: Delete the cluster
echo "[5/5] Deleting lab-cluster..."
gcloud container clusters delete lab-cluster --zone="$ZONE" --quiet

echo ""
echo "=== GSP100 Complete! Click 'Check my progress' on Task 4 for 100/100. ==="
