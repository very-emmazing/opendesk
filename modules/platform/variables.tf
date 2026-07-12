# ── Kubernetes API connection (from cluster module via Terragrunt dependency) ──
variable "kube_host" {
  description = "Kubernetes API server URL. Supplied by the cluster module output kube_host."
  type        = string
}

variable "kube_cluster_ca_certificate" {
  description = "PEM cluster CA certificate (raw PEM, already base64-decoded by kube-hetzner). Supplied by the cluster module output kube_cluster_ca_certificate."
  type        = string
  sensitive   = true
}

variable "kube_client_certificate" {
  description = "PEM client certificate (raw PEM, already base64-decoded). Supplied by the cluster module output kube_client_certificate."
  type        = string
  sensitive   = true
}

variable "kube_client_key" {
  description = "PEM client private key (raw PEM, already base64-decoded). Supplied by the cluster module output kube_client_key."
  type        = string
  sensitive   = true
}

# ── Hetzner Load Balancer references (from cluster module) ─────────────────────
variable "lb_id" {
  description = "ID of the Hetzner Load Balancer. Applied to haproxy-ingress via the load-balancer.hetzner.cloud/name Service annotation so CCM binds the Service to the pre-provisioned LB."
  type        = string
}

variable "lb_ipv4" {
  description = "Public IPv4 address of the Hetzner Load Balancer. Used as the target of the Cloudflare A records."
  type        = string
}

variable "lb_name" {
  description = "Name of the pre-provisioned Hetzner Load Balancer. Set on the haproxy-ingress Service via load-balancer.hetzner.cloud/name so the Hetzner CCM adopts it (by name) instead of creating a second LB."
  type        = string
}

# ── Cloudflare / cert-manager ──────────────────────────────────────────────────
variable "cloudflare_api_token" {
  description = "Cloudflare API token with Zone.DNS:Edit scoped to heinle.eu.org. Used both for cert-manager's DNS-01 ACME solver and for creating the DNS records. Pass via TF_VAR_cloudflare_api_token (never commit it)."
  type        = string
  sensitive   = true
}

variable "cloudflare_zone_id" {
  description = "Cloudflare Zone ID for heinle.eu.org. Find it on the Cloudflare dashboard: Overview → API section (right sidebar) → Zone ID."
  type        = string
}

variable "cloudflare_zone_name" {
  description = "Root domain name of the Cloudflare zone. Must be the parent of base_domain."
  type        = string
  default     = "heinle.eu.org"
}

variable "base_domain" {
  description = "Base domain for the openDesk deployment. Creates A records for '{base_domain}' and '*.{base_domain}'. Must be a subdomain of cloudflare_zone_name."
  type        = string
  default     = "od.heinle.eu.org"
}

variable "letsencrypt_email" {
  description = "Email address for the Let's Encrypt ACME account. Receives certificate expiry warnings."
  type        = string
}
