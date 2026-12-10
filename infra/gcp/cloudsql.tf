resource "random_password" "db" {
  length  = 32
  special = false
}

resource "google_sql_database_instance" "this" {
  name             = "order-saga"
  region           = var.region
  database_version = "POSTGRES_17"

  settings {
    edition           = "ENTERPRISE"
    tier              = "db-f1-micro"
    availability_type = "ZONAL"
    disk_size         = 10
    disk_type         = "PD_SSD"

    location_preference {
      zone = var.zone
    }

    backup_configuration {
      enabled = false
    }

    # Public IP with no authorized networks: only the Cloud SQL Auth Proxy, authorised through IAM, connects.
    ip_configuration {
      ipv4_enabled = true
    }
  }

  deletion_protection = false

  depends_on = [google_project_service.api]
}

resource "google_sql_database" "db" {
  for_each = toset(["orders", "inventory", "payments"])

  name     = each.key
  instance = google_sql_database_instance.this.name
}

resource "google_sql_user" "saga" {
  name     = "saga"
  instance = google_sql_database_instance.this.name
  password = random_password.db.result
}

# Workload Identity without Google service accounts: the Kubernetes ServiceAccounts are the principals.
resource "google_project_iam_member" "cloudsql_client" {
  for_each = toset(["orders", "inventory", "payments"])

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/shop/sa/${each.key}"

  depends_on = [google_container_cluster.this]
}
