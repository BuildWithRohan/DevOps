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

# 2. Install Terraform if Cloud Shell only has the stub
if ! terraform --version 2>/dev/null | grep -q "Terraform v"; then
  echo "[1/4] Installing Terraform..."
  wget -qO- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor --yes -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null
  sudo apt-get update -qq && sudo apt-get install -y -qq terraform
  hash -r
else
  echo "[1/4] Terraform already installed, skipping."
fi

# 3. Download sample Terraform code
echo "[2/4] Downloading GSP233 sample code..."
gcloud storage cp -r gs://spls/gsp233/* "$HOME/"
cd "$HOME/tf-gke-k8s-service-lb"

# 4. Initialize Terraform
echo "[3/4] Initializing Terraform..."
terraform init

# 5. Apply Terraform configuration
echo "[4/4] Deploying GKE cluster and Load Balancer service..."
terraform apply -var="region=${REGION}" -var="location=${ZONE}" -auto-approve

echo ""
echo "=== GSP233 Complete! Verify your progress in the lab panel. ==="
