output "cluster_name" {
  value = google_container_cluster.this.name
}

output "zone" {
  value = var.zone
}

output "instance_connection_name" {
  value = google_sql_database_instance.this.connection_name
}

output "db_user" {
  value = google_sql_user.saga.name
}

output "db_password" {
  value     = random_password.db.result
  sensitive = true
}
