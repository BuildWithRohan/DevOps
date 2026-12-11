#!/bin/bash
set -euo pipefail

export PROJECT_ID=$(gcloud config get-value project)
export REGION=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-region])")

if [ -z "$REGION" ]; then
  export REGION="us-central1"
fi

echo "Project: $PROJECT_ID | Region: $REGION"

# 1. Clone the HashiCorp Learn Terraform Modules repository
rm -rf learn-terraform-modules
git clone https://github.com/hashicorp/learn-terraform-modules.git
cd learn-terraform-modules

# 2. Configure the GCS static website module in main.tf
cat << 'EOF' > main.tf
terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "3.55.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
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
  description = "Name of the buckets to create."
  type        = string
  default     = "${PROJECT_ID}-website"
}
EOF

cat << 'EOF' > outputs.tf
output "bucket-name" {
  description = "Bucket names."
  value       = "module.gcs-static-website-bucket.bucket"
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

# 5. Initialize and apply the module configuration
terraform init
terraform apply -auto-approve

# 6. Upload static website files and make them publicly readable
cd ~
curl -sO https://raw.githubusercontent.com/hashicorp/learn-terraform-modules/master/modules/gcs-static-website-bucket/www/index.html
curl -sO https://raw.githubusercontent.com/hashicorp/learn-terraform-modules/master/modules/gcs-static-website-bucket/www/404.html

gsutil cp *.html "gs://${PROJECT_ID}-website"
gsutil iam ch allUsers:objectViewer "gs://${PROJECT_ID}-website"

echo "Static website live at: https://storage.cloud.google.com/${PROJECT_ID}-website/index.html"
echo "Verify all lab progress checkpoints BEFORE running destroy!"
