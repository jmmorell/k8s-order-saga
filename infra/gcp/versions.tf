terraform {
  # Same version as TERRAFORM_IMAGE in deploy/local/versions.env.
  required_version = "= 1.17.3"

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
