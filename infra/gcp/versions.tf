terraform {
  # Any 1.x from 1.17 on, so a Terraform installed with brew works. tf-check and CI run the exact
  # version pinned in TERRAFORM_IMAGE (deploy/local/versions.env).
  required_version = "~> 1.17"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "= 8.12.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "= 3.9.1"
    }
  }

  # The bucket is not committed: terraform init -backend-config="bucket=$TF_STATE_BUCKET".
  backend "gcs" {
    prefix = "order-saga"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}
