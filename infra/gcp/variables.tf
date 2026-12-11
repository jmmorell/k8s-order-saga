variable "project_id" {
  description = "GCP project ID. No default: it is never committed (GCP_PROJECT in the scripts)."
  type        = string
}

variable "region" {
  description = "Region of the VPC subnet and the Cloud SQL instance."
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "Zone of the zonal GKE cluster and of the Cloud SQL instance."
  type        = string
  default     = "europe-west1-b"
}
