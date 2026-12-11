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

# 5. Work directly in $HOME so ~/main.tf and ~/terraform.tfstate match lab grader expectations
cd "${HOME}"

# Stage 1: Create initial resources in Terraform (30 pts)
cat <<EOF > "${HOME}/main.tf"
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

resource "google_compute_network" "vpc_network" {
  name                    = "terraform-network"
  auto_create_subnetworks = true
}

resource "google_compute_instance" "vm_instance" {
  name         = "terraform-instance"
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
}
EOF

/usr/local/bin/terraform init -input=false
/usr/local/bin/terraform apply -auto-approve -input=false

# Stage 2: Change the infrastructure — add tags + static external IP on debian-12 (20 pts)
cat <<EOF > "${HOME}/main.tf"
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

resource "google_compute_network" "vpc_network" {
  name                    = "terraform-network"
  auto_create_subnetworks = true
}

resource "google_compute_address" "vm_static_ip" {
  name   = "terraform-static-ip"
  region = "${REGION}"
}

resource "google_compute_instance" "vm_instance" {
  name         = "terraform-instance"
  machine_type = "e2-micro"
  zone         = "${ZONE}"
  tags         = ["web", "dev"]

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    network = google_compute_network.vpc_network.self_link
    access_config {
      nat_ip = google_compute_address.vm_static_ip.address
    }
  }
}
EOF

/usr/local/bin/terraform apply -auto-approve -input=false

# Stage 3A: Make destructive changes — swap boot disk image to cos-cloud/cos-stable (10 pts)
sed -i 's|debian-cloud/debian-12|cos-cloud/cos-stable|g' "${HOME}/main.tf"
/usr/local/bin/terraform apply -auto-approve -input=false

# Stage 3B: Make destructive changes — destroy infrastructure (10 pts)
/usr/local/bin/terraform destroy -auto-approve -input=false

# Stage 4: Recreate full stack with debian-12 + resource dependencies & bucket-dependent instance (100/100 pts)
cat <<EOF > "${HOME}/main.tf"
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

resource "google_compute_network" "vpc_network" {
  name                    = "terraform-network"
  auto_create_subnetworks = true
}

resource "google_compute_address" "vm_static_ip" {
  name   = "terraform-static-ip"
  region = "${REGION}"
}

resource "google_compute_instance" "vm_instance" {
  name         = "terraform-instance"
  machine_type = "e2-micro"
  zone         = "${ZONE}"
  tags         = ["web", "dev"]

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    network = google_compute_network.vpc_network.self_link
    access_config {
      nat_ip = google_compute_address.vm_static_ip.address
    }
  }
}

resource "google_storage_bucket" "example_bucket" {
  name          = "${PROJECT_ID}-tf-bucket"
  location      = "US"
  force_destroy = true

  website {
    main_page_suffix = "index.html"
    not_found_page   = "404.html"
  }
}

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

/usr/local/bin/terraform apply -auto-approve -input=false

# 6. Verify created resources
echo "--- Compute Instances ---"
gcloud compute instances list --project="${PROJECT_ID}" \
  --format="table(name,zone.basename(),machineType.basename(),networkInterfaces[0].accessConfigs[0].natIP,tags.items,status)"

echo "Done! Click 'Check my progress' on all 5 checkpoints."
