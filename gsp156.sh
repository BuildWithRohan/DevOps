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
echo " GSP156: Terraform Fundamentals"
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

# 5. Create Terraform working directory and instance.tf
WORK_DIR="${HOME}/gsp156-terraform"
mkdir -p "${WORK_DIR}"
cd "${WORK_DIR}"

cat <<EOF > instance.tf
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

resource "google_compute_instance" "default" {
  project      = "${PROJECT_ID}"
  zone         = "${ZONE}"
  name         = "terraform"
  machine_type = "e2-medium"

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    network = "default"
    access_config {
    }
  }
}
EOF

# 6. Initialize, validate, and apply
/usr/local/bin/terraform init -input=false
/usr/local/bin/terraform validate
/usr/local/bin/terraform plan -input=false
/usr/local/bin/terraform apply -auto-approve -input=false

# 7. Verify VM creation
gcloud compute instances describe terraform \
  --project="${PROJECT_ID}" \
  --zone="${ZONE}" \
  --format="table(name,zone.basename(),machineType.basename(),status)"

echo "Done! Click 'Check my progress' in the lab instructions."
