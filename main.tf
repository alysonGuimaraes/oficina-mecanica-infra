# ==========================================
# 1. VPC AND NETWORKING
# ==========================================
resource "google_compute_network" "main_vpc" {
  name                    = "autogarage-vpc"
  auto_create_subnetworks = false
}

# Public Subnet (For internet access components, Load Balancers, etc)
resource "google_compute_subnetwork" "public_subnet" {
  name          = "autogarage-public-subnet"
  ip_cidr_range = "10.0.1.0/24"
  region        = var.region
  network       = google_compute_network.main_vpc.id
}

# Private Subnet (For API Pods and Database communication only)
resource "google_compute_subnetwork" "private_subnet" {
  name                     = "autogarage-private-subnet"
  ip_cidr_range            = "10.0.2.0/24"
  region                   = var.region
  network                  = google_compute_network.main_vpc.id
  private_ip_google_access = true
}

# Cloud Router + Cloud NAT (outbound internet for private nodes)
resource "google_compute_router" "nat_router" {
  name    = "autogarage-nat-router"
  region  = var.region
  network = google_compute_network.main_vpc.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "autogarage-nat"
  router                             = google_compute_router.nat_router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  depends_on = [
    google_compute_subnetwork.public_subnet,
    google_compute_subnetwork.private_subnet
  ]
}

# ==========================================
# 2. ARTIFACT REGISTRY
# ==========================================
resource "google_artifact_registry_repository" "api_repo" {
  location      = var.region
  repository_id = "autogarage-api-repo"
  description   = "Docker repository for AutoGarage API images"
  format        = "DOCKER"
}

# ==========================================
# 3. CLOUD SQL (POSTGRESQL) - PRIVATE NETWORK
# ==========================================
# Required block to allow Cloud SQL to use private IP within our VPC
resource "google_compute_global_address" "private_ip_address" {
  name          = "autogarage-private-ip-address"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.main_vpc.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.main_vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_address.name]

  # If the API refuses to delete the connection because a producer (e.g. a
  # just-deleted Cloud SQL instance) still references it, remove the VPC peering
  # instead so the network and subnets can be destroyed without manual steps.
  deletion_policy = "REMOVE_PEERING"

  # Tear the peering down before the subnets/network.
  depends_on = [
    google_compute_subnetwork.public_subnet,
    google_compute_subnetwork.private_subnet
  ]
}

resource "google_sql_database_instance" "postgres_instance" {
  name                = "autogarage-db-instance"
  database_version    = "POSTGRES_15"
  region              = var.region
  deletion_protection = var.delete_protection

  settings {
    tier = "db-f1-micro"

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.main_vpc.id
    }

    # Point-in-time recovery requires backups enabled.
    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
    }
  }

  depends_on = [google_service_networking_connection.private_vpc_connection]
}

resource "google_sql_user" "db_user" {
  name     = "autogarage_admin"
  instance = google_sql_database_instance.postgres_instance.name
  password = var.db_password
}

# ==========================================
# 5. GKE CLUSTER (KUBERNETES)
# ==========================================
resource "google_container_cluster" "primary_cluster" {
  name                = "autogarage-k8s-cluster"
  location            = var.region
  deletion_protection = var.delete_protection

  # Delete default node pool to use a custom one
  remove_default_node_pool = true
  initial_node_count       = 1

  network    = google_compute_network.main_vpc.name
  subnetwork = google_compute_subnetwork.private_subnet.name

  # Ensure the cluster nodes only get private IPs
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.16.0.0/28"
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # Enables the CRDs (Gateway, HTTPRoute, GCPBackendPolicy) used by the shared Gateway.
  gateway_api_config {
    channel = "CHANNEL_STANDARD"
  }
}

resource "google_container_node_pool" "primary_nodes" {
  name       = "autogarage-node-pool"
  location   = var.region
  cluster    = google_container_cluster.primary_cluster.name
  node_count = 1

  autoscaling {
    total_max_node_count = 3
  }

  node_config {
    machine_type = "e2-medium"

    boot_disk {
      size_gb = 20
    }

    # Required scopes for nodes to pull images from Artifact Registry
    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform"
    ]
  }
}

# ==========================================
# 9. JWT SIGNING KEYS
# ==========================================
# One HS256 key per token kind. Terraform generates them and stores them only in
# Secret Manager. The release pipeline and the serverless functions read the
# latest version, so nobody copies the value by hand.
resource "random_password" "jwt_employee" {
  length  = 64
  special = false
}

resource "random_password" "jwt_customer" {
  length  = 64
  special = false
}

resource "google_secret_manager_secret" "jwt_employee_key" {
  secret_id = "autogarage-jwt-employee-key"

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "jwt_employee_key" {
  secret      = google_secret_manager_secret.jwt_employee_key.id
  secret_data = random_password.jwt_employee.result
}

resource "google_secret_manager_secret" "jwt_customer_key" {
  secret_id = "autogarage-jwt-customer-key"

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "jwt_customer_key" {
  secret      = google_secret_manager_secret.jwt_customer_key.id
  secret_data = random_password.jwt_customer.result
}

# The pipeline reads the keys to configure the API at release time.
resource "google_secret_manager_secret_iam_member" "jwt_employee_pipeline" {
  secret_id = google_secret_manager_secret.jwt_employee_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.pipeline_service_account}"
}

resource "google_secret_manager_secret_iam_member" "jwt_customer_pipeline" {
  secret_id = google_secret_manager_secret.jwt_customer_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.pipeline_service_account}"
}

# ==========================================
# 10. PASSWORD PEPPER
# ==========================================
# Pepper added to every password before hashing (SHA-512). The API verifies logins with it, the
# database seed hashes the bootstrap admin with it, and auth_employee verifies employee logins.
# It must never change once employees exist: a different pepper invalidates every stored hash.
# Terraform generates it and stores it only in Secret Manager.
resource "random_password" "password_pepper" {
  length  = 64
  special = false
}

resource "google_secret_manager_secret" "password_pepper" {
  secret_id = "autogarage-password-pepper"

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "password_pepper" {
  secret      = google_secret_manager_secret.password_pepper.id
  secret_data = random_password.password_pepper.result
}

# The pipeline reads the pepper at release time (API) and when seeding the database (db repository).
resource "google_secret_manager_secret_iam_member" "password_pepper_pipeline" {
  secret_id = google_secret_manager_secret.password_pepper.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.pipeline_service_account}"
}

# ==========================================
# 11. AUTHENTICATION FUNCTIONS: NETWORK AND IDENTITIES
# ==========================================
# Each function runs with its own service account, which can read only the secrets it needs.
# The functions are deployed by oficina-mecanica-serverless (deploy-functions.yml).
resource "google_project_service" "functions_apis" {
  for_each = toset([
    "cloudfunctions.googleapis.com",
    "run.googleapis.com",
    "cloudbuild.googleapis.com",
    "artifactregistry.googleapis.com",
    "vpcaccess.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

resource "google_service_account" "auth_customer" {
  account_id   = "auth-customer"
  display_name = "Customer authentication function"
}

resource "google_service_account" "auth_employee" {
  account_id   = "auth-employee"
  display_name = "Employee authentication function"
}

# The function reaches the private IP of Cloud SQL through this connector (egress: private-ranges-only).
resource "google_vpc_access_connector" "functions" {
  name          = "autogarage-connector"
  region        = var.region
  network       = google_compute_network.main_vpc.name
  ip_cidr_range = "192.168.0.0/28"
  min_instances = 2
  max_instances = 3

  depends_on = [google_project_service.functions_apis]
}

resource "google_secret_manager_secret_iam_member" "customer_function_jwt" {
  secret_id = google_secret_manager_secret.jwt_customer_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.auth_customer.email}"
}

resource "google_secret_manager_secret_iam_member" "employee_function_jwt" {
  secret_id = google_secret_manager_secret.jwt_employee_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.auth_employee.email}"
}

resource "google_secret_manager_secret_iam_member" "employee_function_pepper" {
  secret_id = google_secret_manager_secret.password_pepper.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.auth_employee.email}"
}

# The pipeline deploys the functions as these service accounts.
resource "google_service_account_iam_member" "pipeline_acts_as_customer_function" {
  service_account_id = google_service_account.auth_customer.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${var.pipeline_service_account}"
}

resource "google_service_account_iam_member" "pipeline_acts_as_employee_function" {
  service_account_id = google_service_account.auth_employee.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${var.pipeline_service_account}"
}

# The authentication functions are public by design (study project). Each one still validates its own
# input and only issues tokens for valid credentials. The functions are deployed by the serverless workflow;
# if this stack is applied before the first deploy, these bindings fail until the services exist.
resource "google_cloud_run_service_iam_member" "auth_customer_public" {
  project  = var.project_id
  location = var.region
  service  = "auth-customer"
  role     = "roles/run.invoker"
  member   = "allUsers"
}

resource "google_cloud_run_service_iam_member" "auth_employee_public" {
  project  = var.project_id
  location = var.region
  service  = "auth-employee"
  role     = "roles/run.invoker"
  member   = "allUsers"
}
