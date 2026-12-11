#!/bin/bash
set -euo pipefail

export PROJECT_ID=$(gcloud config get-value project)
export REGION=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-region])")

if [ -z "$REGION" ]; then
  export REGION="us-central1"
fi

echo "Project: $PROJECT_ID | Region: $REGION"

# 0. Install real Terraform binary (Cloud Shell's stub wrapper exits 0 without installing)
if [ ! -f /usr/bin/terraform ]; then
  echo "Installing Terraform..."
  wget -qO - https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor --yes -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
  sudo apt-get update -qq && sudo apt-get install -y -qq terraform
fi

# 1. Clone the HashiCorp Learn Terraform Modules repository
rm -rf learn-terraform-modules
git clone https://github.com/hashicorp/learn-terraform-modules.git
cd learn-terraform-modules

# 2. Configure main.tf with both the Registry simple_bucket module and local website module
cat << 'EOF' > main.tf
provider "google" {
  project = var.project_id
  region  = var.region
}

module "gcs-bucket" {
  source  = "terraform-google-modules/cloud-storage/google//modules/simple_bucket"
  version = "~> 5.0"

  name       = "${var.project_id}-bucket"
  project_id = var.project_id
  location   = "US"
}

module "gcs-static-website-bucket" {
  source = "./modules/gcs-static-website-bucket"

  name       = var.name
  project_id = var.project_id
  location   = "US"

  lifecycle_rules = [{
    action = {
      type = "Delete"
    }
    condition = {
      age        = 365
      with_state = "ANY"
    }
  }]
}
EOF

# 3. Create variables.tf and outputs.tf
cat << EOF > variables.tf
variable "project_id" {
  description = "The ID of the project in which to provision resources."
  type        = string
  default     = "${PROJECT_ID}"
}

variable "region" {
  description = "The region in which to provision resources."
  type        = string
  default     = "${REGION}"
}

variable "name" {
  description = "Name of the website bucket to create."
  type        = string
  default     = "${PROJECT_ID}-website"
}
EOF

cat << 'EOF' > outputs.tf
output "bucket-name" {
  description = "Registry bucket name."
  value       = module.gcs-bucket.name
}

output "website-bucket-name" {
  description = "Website bucket name."
  value       = module.gcs-static-website-bucket.bucket.name
}
EOF

# 4. Build the local module directory and files
mkdir -p modules/gcs-static-website-bucket

cat << 'EOF' > modules/gcs-static-website-bucket/website.tf
resource "google_storage_bucket" "bucket" {
  name                        = var.name
  project                     = var.project_id
  location                    = var.location
  force_destroy               = var.force_destroy
  uniform_bucket_level_access = true

  versioning {
    enabled = var.versioning
  }

  dynamic "lifecycle_rule" {
    for_each = var.lifecycle_rules
    content {
      action {
        type          = lifecycle_rule.value.action.type
        storage_class = lookup(lifecycle_rule.value.action, "storage_class", null)
      }
      condition {
        age                   = lookup(lifecycle_rule.value.condition, "age", null)
        created_before        = lookup(lifecycle_rule.value.condition, "created_before", null)
        with_state            = lookup(lifecycle_rule.value.condition, "with_state", null)
        matches_storage_class = lookup(lifecycle_rule.value.condition, "matches_storage_class", null)
        num_newer_versions    = lookup(lifecycle_rule.value.condition, "num_newer_versions", null)
      }
    }
  }

  website {
    main_page_suffix = "index.html"
    not_found_page   = "404.html"
  }
}
EOF

cat << 'EOF' > modules/gcs-static-website-bucket/variables.tf
variable "name" {
  description = "The name of the bucket."
  type        = string
}

variable "project_id" {
  description = "The ID of the project to create the bucket in."
  type        = string
}

variable "location" {
  description = "The location of the bucket."
  type        = string
  default     = "EU"
}

variable "force_destroy" {
  description = "When deleting a bucket, this boolean option will delete all contained objects. If false, Terraform will fail to delete buckets which contain objects."
  type        = bool
  default     = true
}

variable "versioning" {
  description = "While true, bucket versioning will be enabled."
  type        = bool
  default     = true
}

variable "lifecycle_rules" {
  description = "The bucket's Lifecycle Rules."
  type = list(object({
    action    = any
    condition = any
  }))
  default = []
}
EOF

cat << 'EOF' > modules/gcs-static-website-bucket/outputs.tf
output "bucket" {
  description = "The created storage bucket."
  value       = google_storage_bucket.bucket
}
EOF

# 5. Initialize Terraform and import any pre-existing buckets before applying
/usr/bin/terraform init -upgrade

if gcloud storage buckets describe "gs://${PROJECT_ID}-bucket" >/dev/null 2>&1; then
  /usr/bin/terraform import module.gcs-bucket.google_storage_bucket.bucket "${PROJECT_ID}-bucket" || true
fi

if gcloud storage buckets describe "gs://${PROJECT_ID}-website" >/dev/null 2>&1; then
  /usr/bin/terraform import module.gcs-static-website-bucket.google_storage_bucket.bucket "${PROJECT_ID}-website" || true
fi

/usr/bin/terraform apply -auto-approve

# 6. Upload static website files and make them publicly readable
cd ~
curl -sO https://raw.githubusercontent.com/hashicorp/learn-terraform-modules/master/modules/gcs-static-website-bucket/www/index.html
curl -sO https://raw.githubusercontent.com/hashicorp/learn-terraform-modules/master/modules/gcs-static-website-bucket/www/404.html

gcloud storage cp index.html 404.html "gs://${PROJECT_ID}-website/"
gcloud storage buckets add-iam-policy-binding "gs://${PROJECT_ID}-website" \
  --member="allUsers" \
  --role="roles/storage.objectViewer"

echo "Static website live at: https://storage.cloud.google.com/${PROJECT_ID}-website/index.html"
echo "Verify 100/100 score in the lab panel BEFORE running terraform destroy!"
