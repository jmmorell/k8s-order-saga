locals {
  cluster_name = "order-saga"
  apis         = toset(["container", "sqladmin", "compute", "cloudresourcemanager"])
}

data "google_project" "this" {
  project_id = var.project_id

  depends_on = [google_project_service.api]
}

resource "google_project_service" "api" {
  for_each = local.apis

  project            = var.project_id
  service            = "${each.key}.googleapis.com"
  disable_on_destroy = false
}

resource "google_compute_network" "vpc" {
  name                    = "order-saga"
  auto_create_subnetworks = false

  depends_on = [google_project_service.api]
}

resource "google_compute_subnetwork" "nodes" {
  name                     = "order-saga-${var.region}"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = "10.10.0.0/20"
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.20.0.0/16"
  }

  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.30.0.0/20"
  }
}

resource "google_container_cluster" "this" {
  name     = local.cluster_name
  location = var.zone

  network    = google_compute_network.vpc.id
  subnetwork = google_compute_subnetwork.nodes.id

  # The default pool is created and removed at once; google_container_node_pool.pool is the only pool.
  # Works on any GKE version (see ADR 0011); the provider's deprecation warning is accepted.
  remove_default_node_pool = true
  initial_node_count       = 1

  # Dataplane V2: Cilium, enforces NetworkPolicy.
  datapath_provider = "ADVANCED_DATAPATH"

  release_channel {
    channel = "REGULAR"
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  gateway_api_config {
    channel = "CHANNEL_STANDARD"
  }

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  # Workload telemetry goes to our own stack (ADR 0008), not to Google Cloud Operations.
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }

  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }

  deletion_protection = false

  depends_on = [google_project_service.api]
}

resource "google_container_node_pool" "pool" {
  name     = "pool"
  cluster  = google_container_cluster.this.id
  location = var.zone

  node_count = 3

  node_config {
    machine_type = "e2-standard-2"
    spot         = true
    disk_size_gb = 30
    disk_type    = "pd-balanced"

    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }
  }
}
