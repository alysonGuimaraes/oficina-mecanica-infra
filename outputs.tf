output "artifact_registry_url" {
  description = "The URL of the Artifact Registry repository"
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.api_repo.repository_id}"
}

output "database_private_ip" {
  description = "The internal IP address of the Cloud SQL instance"
  value       = google_sql_database_instance.postgres_instance.private_ip_address
}

output "gateway_ip" {
  description = "Static IP of the shared Gateway"
  value       = google_compute_global_address.gateway.address
}

output "gateway_hostname" {
  description = "Public hostname of the Gateway (sslip.io, no domain required)"
  value       = local.gateway_hostname
}

output "security_policy_name" {
  description = "Cloud Armor policy the API backend attaches to"
  value       = google_compute_security_policy.api_rate_limit.name
}

output "kubernetes_cluster_name" {
  description = "The name of the GKE cluster"
  value       = google_container_cluster.primary_cluster.name
}