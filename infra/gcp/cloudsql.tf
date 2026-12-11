resource "random_password" "db" {
  length  = 32
  special = false
}

# A deleted Cloud SQL instance name stays reserved for about a week, so each instance gets a
# random suffix and a run after a teardown does not collide with the previous one.
resource "random_id" "sql" {
  byte_length = 2
}

resource "google_sql_database_instance" "this" {
  name             = "order-saga-${random_id.sql.hex}"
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

  # The instance is destroyed anyway; dropping a database with live connections can fail.
  deletion_policy = "ABANDON"
}

resource "google_sql_user" "saga" {
  name     = "saga"
  instance = google_sql_database_instance.this.name
  password = random_password.db.result

  # The user owns objects, so dropping it can fail; deleting the instance removes it.
  deletion_policy = "ABANDON"
}

# Workload Identity without Google service accounts: the Kubernetes ServiceAccounts are the principals.
resource "google_project_iam_member" "cloudsql_client" {
  for_each = toset(["orders", "inventory", "payments"])

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/shop/sa/${each.key}"

  depends_on = [google_container_cluster.this]
}
