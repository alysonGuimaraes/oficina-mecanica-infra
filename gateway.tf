# ==========================================
# 6. SHARED GATEWAY (entry point, TLS and rate limit)
# ==========================================
# The Gateway resource itself is a Kubernetes object: see k8s/shared/gateway.yaml,
# applied by the infra workflow after the cluster is ready. Terraform creates
# what the Gateway references: the static IP, the certificate and the Cloud Armor policy.

# Static global IP for the external Application Load Balancer.
resource "google_compute_global_address" "gateway" {
  name = "autogarage-gateway-ip"
}

# No domain is available for this study project, so the hostname is built from the
# IP with sslip.io, which resolves <a-b-c-d>.sslip.io to a.b.c.d.
locals {
  gateway_hostname = "${replace(google_compute_global_address.gateway.address, ".", "-")}.sslip.io"
}

# Google-managed certificate. The Gateway references it by name (pre-shared-certs),
# which is the form validated in the spike (RFC-002).
resource "google_compute_managed_ssl_certificate" "gateway" {
  name = "autogarage-cert"

  managed {
    domains = [local.gateway_hostname]
  }
}

# Cloud Armor policy: limits each client IP to 10 requests per 60 seconds, then
# answers 429. It is attached to the API backend by the API repository
# (GCPBackendPolicy in k8s/), as validated in the spike (RFC-002).
resource "google_compute_security_policy" "api_rate_limit" {
  name        = "autogarage-api-rate-limit"
  description = "Per-IP rate limit for the public API routes"

  rule {
    action      = "throttle"
    priority    = 1000
    description = "10 requests per 60 seconds per IP"

    match {
      versioned_expr = "SRC_IPS_V1"

      config {
        src_ip_ranges = ["*"]
      }
    }

    rate_limit_options {
      conform_action = "allow"
      exceed_action  = "deny(429)"
      enforce_on_key = "IP"

      rate_limit_threshold {
        count        = 10
        interval_sec = 60
      }
    }
  }

  # Default rule: anything not matched above is allowed.
  rule {
    action      = "allow"
    priority    = 2147483647
    description = "default rule"

    match {
      versioned_expr = "SRC_IPS_V1"

      config {
        src_ip_ranges = ["*"]
      }
    }
  }
}
