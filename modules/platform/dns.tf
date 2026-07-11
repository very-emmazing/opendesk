# ═════════════════════════════════════════════════════════════════════════════
# Cloudflare DNS records for openDesk
#
# Both records point at the Hetzner Load Balancer's public IP (var.lb_ipv4,
# supplied by the cluster module). The LB distributes HTTPS traffic to
# haproxy-ingress pods across agent nodes.
#
# proxied = false is MANDATORY for two reasons:
#   1. Let's Encrypt DNS-01 ACME challenge: cert-manager reads TXT records
#      directly via recursive DNS. Cloudflare's proxy layer rewrites certain
#      DNS responses and can interfere with TXT record propagation, causing
#      certificate issuance to fail.
#   2. WebSocket connections: Several openDesk services (Collabora Online,
#      Nextcloud Talk, Element) use long-lived WebSocket connections. The free
#      Cloudflare proxy has a 100-second WebSocket timeout that breaks these.
# ═════════════════════════════════════════════════════════════════════════════

locals {
  # The Hetzner Load Balancer's public IP, created in the cluster module and
  # passed in via the Terragrunt dependency. A stable address independent of
  # individual node IPs or rescheduling events.
  ingress_ip = var.lb_ipv4

  # Record names are written as full FQDNs. The Cloudflare v5 provider accepts
  # either a zone-relative label or a full name; using the FQDN removes any
  # ambiguity about the provider appending the zone. The record still belongs
  # to the zone selected by var.cloudflare_zone_id.
  apex_fqdn     = var.base_domain        # e.g. od.heinle.eu.org
  wildcard_fqdn = "*.${var.base_domain}" # e.g. *.od.heinle.eu.org
}

# Wildcard A record: *.od.heinle.eu.org → LB IP
# Catches all openDesk sub-services: portal.od.heinle.eu.org, mail.od.heinle.eu.org, etc.
resource "cloudflare_dns_record" "wildcard" {
  zone_id = var.cloudflare_zone_id
  name    = local.wildcard_fqdn
  content = local.ingress_ip
  type    = "A"
  proxied = false
  ttl     = 300
}

# Apex A record: od.heinle.eu.org → LB IP
# Required for the openDesk portal to be reachable at the bare base domain.
resource "cloudflare_dns_record" "apex" {
  zone_id = var.cloudflare_zone_id
  name    = local.apex_fqdn
  content = local.ingress_ip
  type    = "A"
  proxied = false
  ttl     = 300
}
