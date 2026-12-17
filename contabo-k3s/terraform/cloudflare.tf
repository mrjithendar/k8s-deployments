# The hostname of the web apps, at Cloudflare, pointed at whichever load balancer var.load_balancer chooses. Nothing
# here exists unless var.cloudflare is set, and then CLOUDFLARE_API_TOKEN must be (DNS edit; with "cloudflare" also
# Load Balancers edit on the zone and Load Balancing: Monitors and Pools edit on the account).
#   dns         round-robin DNS, free: one proxied A record per worker. Cloudflare picks one per request and retries
#               another when a worker does not answer; there are no health checks.
#   haproxy     a proxied A record for the HAProxy server (role lb), which spreads TCP 80/443 over the workers
#   cloudflare  a Cloudflare load balancer over the workers' 80/443, with TCP health checks (a paid Cloudflare add-on)
# All keep Cloudflare in front, so the gateway reads the visitor's address from CF-Connecting-IP in every mode.
# Records for the hostname that were not made here (another cluster's, say) are left alone: with "dns" they stay in
# the rotation beside the workers until they are deleted at Cloudflare.
locals {
  lb_node = one([for name, node in local.nodes : name if node.role == "lb"])
  workers = sort([for name, node in local.nodes : name if node.role == "agent"])
  # The nodes whose addresses get an A record for the hostname, one record each.
  cf_record = var.cloudflare == null ? [] : (
    var.load_balancer == "dns" ? local.workers :
    var.load_balancer == "haproxy" ? [for name in [local.lb_node] : name if name != null] : []
  )
  # The GUI nodes (the Ubuntu desktop, deploy/minikube/ubuntu-desktop) that are workers in this plan: one DNS-only A
  # record each for var.cloudflare.rdp_hostname. HAProxy there takes RDP on 3389 to the Istio gateway, which lets only
  # the desktop's allow-list through.
  rdp_record = try(var.cloudflare.rdp_hostname, null) == null ? [] : sort([
    for name, labels in var.node_labels : name if lookup(labels, "moks.io/gui", "") == "true" && contains(local.workers, name)
  ])
  cf_balancer    = var.cloudflare != null && var.load_balancer == "cloudflare" ? { web = var.cloudflare } : {}
  cf_description = "${var.cluster_name} contabo-k3s (Terraform)"
  # The Cloudflare health-check region nearest each Contabo region. The base Load Balancing plan checks from one
  # region, and a pool without check_regions asks for all of them.
  cf_check_region = {
    "EU"         = "WEU"
    "UK"         = "WEU"
    "US-central" = "ENAM"
    "US-east"    = "ENAM"
    "US-west"    = "WNAM"
    "SIN"        = "SEAS"
    "AUS"        = "OC"
    "JPN"        = "NEAS"
    "IND"        = "SAS"
  }
}

resource "cloudflare_dns_record" "web" {
  for_each = toset(local.cf_record)

  zone_id = var.cloudflare.zone_id
  name    = var.cloudflare.hostname
  type    = "A"
  content = local.ipv4[each.key]
  proxied = true
  ttl     = 1
  comment = "${local.cf_description}: ${each.key}"
}

# Not proxied: Cloudflare's proxy carries HTTP(S) only, and RDP must reach the worker itself.
resource "cloudflare_dns_record" "rdp" {
  for_each = toset(local.rdp_record)

  zone_id = var.cloudflare.zone_id
  name    = var.cloudflare.rdp_hostname
  type    = "A"
  content = local.ipv4[each.key]
  proxied = false
  ttl     = 1
  comment = "${local.cf_description}: ${each.key} (RDP, DNS only)"
}

resource "cloudflare_load_balancer_monitor" "web" {
  for_each = local.cf_balancer

  account_id  = each.value.account_id
  description = local.cf_description
  type        = "tcp"
  port        = 443
  interval    = 60
}

resource "cloudflare_load_balancer_pool" "workers" {
  for_each = local.cf_balancer

  account_id    = each.value.account_id
  name          = "${var.cluster_name}-workers"
  description   = local.cf_description
  monitor       = cloudflare_load_balancer_monitor.web[each.key].id
  check_regions = [local.cf_check_region[var.region]]
  origins       = [for name in local.workers : { name = name, address = local.ipv4[name], enabled = true }]
}

resource "cloudflare_load_balancer" "web" {
  for_each = local.cf_balancer

  zone_id       = each.value.zone_id
  name          = each.value.hostname
  description   = local.cf_description
  default_pools = [cloudflare_load_balancer_pool.workers[each.key].id]
  fallback_pool = cloudflare_load_balancer_pool.workers[each.key].id
  proxied       = true
}
