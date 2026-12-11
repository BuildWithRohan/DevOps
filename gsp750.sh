#!/usr/bin/env bash
set -euo pipefail

# 1. Resolve active project ID
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
  echo "ERROR: No active GCP project set. Run 'gcloud config set project <PROJECT_ID>' first."
  exit 1
fi

# 2. Resolve dynamic zone cleanly via Python JSON parser
ZONE="$(gcloud compute project-info describe --project="${PROJECT_ID}" --format="json" 2>/dev/null \
  | python3 -c "import sys,json; items=json.load(sys.stdin).get('commonInstanceMetadata',{}).get('items',[]); print(next((i['value'] for i in items if i['key']=='google-compute-default-zone'), ''))" 2>/dev/null || true)"

if [[ -z "${ZONE}" ]]; then
  ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
fi
if [[ -z "${ZONE}" || "${ZONE}" == "(unset)" ]]; then
  read -rp "Enter your assigned lab zone (from the lab instructions panel): " ZONE
fi

REGION="${ZONE%-*}"

echo "=============================================="
echo " GSP750: Infrastructure as Code with Terraform"
echo " Project : ${PROJECT_ID}"
echo " Region  : ${REGION}"
echo " Zone    : ${ZONE}"
echo "=============================================="

# 3. Configure gcloud region/zone
gcloud config set compute/region "${REGION}" --quiet || true
gcloud config set compute/zone "${ZONE}" --quiet || true

# 4. Install real Terraform binary directly to /usr/local/bin (bypasses Cloud Shell stub)
if [[ ! -x /usr/local/bin/terraform ]]; then
  echo "Installing Terraform 1.10.5..."
  TF_VERSION="1.10.5"
  wget -q "https://releases.hashicorp.com/terraform/${TF_VERSION}/terraform_${TF_VERSION}_linux_amd64.zip" -O /tmp/terraform.zip
  sudo unzip -o /tmp/terraform.zip -d /usr/local/bin/
  rm -f /tmp/terraform.zip
fi

/usr/local/bin/terraform -version

# 5. Create Terraform working directory and write main.tf
WORK_DIR="${HOME}/gsp750-terraform"
mkdir -p "${WORK_DIR}"
cd "${WORK_DIR}"

write_main_tf() {
  local disk_image="$1"
  cat <<EOF > main.tf
terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = "${PROJECT_ID}"
  region  = "${REGION}"
  zone    = "${ZONE}"
}

# VPC Network
resource "google_compute_network" "vpc_network" {
  name                    = "terraform-network"
  auto_create_subnetworks = true
}

# Static External IP
resource "google_compute_address" "vm_static_ip" {
  name   = "terraform-static-ip"
  region = "${REGION}"
}

# Primary Compute Instance with Tags, Static IP, and configurable boot disk image
resource "google_compute_instance" "vm_instance" {
  name         = "terraform-instance"
  machine_type = "e2-micro"
  zone         = "${ZONE}"
  tags         = ["web", "dev"]

  boot_disk {
    initialize_params {
      image = "${disk_image}"
    }
  }

  network_interface {
    network = google_compute_network.vpc_network.self_link
    access_config {
      nat_ip = google_compute_address.vm_static_ip.address
    }
  }
}

# Cloud Storage Bucket for Explicit Dependency
resource "google_storage_bucket" "example_bucket" {
  name          = "${PROJECT_ID}-tf-bucket"
  location      = "US"
  force_destroy = true

  website {
    main_page_suffix = "index.html"
    not_found_page   = "404.html"
  }
}

# Secondary Compute Instance depending on Bucket
resource "google_compute_instance" "another_instance" {
  name         = "terraform-instance-2"
  machine_type = "e2-micro"
  zone         = "${ZONE}"

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    network = google_compute_network.vpc_network.self_link
    access_config {
    }
  }

  depends_on = [
    google_storage_bucket.example_bucket,
  ]
}
EOF
}

# 6. Initial apply with debian-12
write_main_tf "debian-cloud/debian-12"
/usr/local/bin/terraform init -input=false
/usr/local/bin/terraform validate
/usr/local/bin/terraform plan -input=false
/usr/local/bin/terraform apply -auto-approve -input=false

# 7. Destructive change checkpoint: modify main.tf disk image to debian-11 and apply
write_main_tf "debian-cloud/debian-11"
/usr/local/bin/terraform plan -input=false
/usr/local/bin/terraform apply -auto-approve -input=false

# 8. Verify created resources
echo "--- Compute Instances ---"
gcloud compute instances list --project="${PROJECT_ID}" \
  --format="table(name,zone.basename(),machineType.basename(),networkInterfaces[0].accessConfigs[0].natIP,tags.items,status)"

echo "--- VPC Networks ---"
gcloud compute networks list --project="${PROJECT_ID}" --filter="name=terraform-network"

echo "--- Storage Buckets ---"
gcloud storage buckets list --project="${PROJECT_ID}" --filter="name=${PROJECT_ID}-tf-bucket"

echo "Done! Click 'Check my progress' on all checkpoints in the lab instructions."
