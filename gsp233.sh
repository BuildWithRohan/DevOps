#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP233: Deploy Kubernetes Load Balancer Service with Terraform ==="

# 1. Detect or prompt for ZONE and derive REGION
ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-east1-d): " ZONE
fi
REGION="${ZONE%-*}"
PROJECT_ID=$(gcloud config get-value project)

echo "Project: $PROJECT_ID | Region: $REGION | Zone: $ZONE"

# 2. Download sample Terraform code
echo "[1/3] Downloading GSP233 sample code..."
gcloud storage cp -r gs://spls/gsp233/* "$HOME/"
cd "$HOME/tf-gke-k8s-service-lb"

# 3. Initialize Terraform
echo "[2/3] Initializing Terraform..."
terraform init

# 4. Apply Terraform configuration
echo "[3/3] Deploying GKE cluster and Load Balancer service..."
terraform apply -var="region=${REGION}" -var="location=${ZONE}" -auto-approve

echo ""
echo "=== GSP233 Complete! Verify your progress in the lab panel. ==="
