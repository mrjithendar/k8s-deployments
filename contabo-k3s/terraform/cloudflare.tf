# The hostname of the web apps, at Cloudflare, pointed at whichever load balancer var.load_balancer chooses. Nothing
# here exists unless var.cloudflare is set, and then CLOUDFLARE_API_TOKEN must be (DNS edit; with "cloudflare" also
# Load Balancers edit on the zone and Load Balancing: Monitors and Pools edit on the account).
#   haproxy     a proxied A record for the HAProxy server (role lb), which spreads TCP 80/443 over the workers
#   cloudflare  a Cloudflare load balancer over the workers' 80/443, with TCP health checks (a paid Cloudflare add-on)
# Both keep Cloudflare in front, so the gateway reads the visitor's address from CF-Connecting-IP in either mode.
locals {
  lb_node        = one([for name, node in var.nodes : name if node.role == "lb"])
  workers        = sort([for name, node in var.nodes : name if node.role == "agent"])
  cf_record      = var.cloudflare != null && var.load_balancer == "haproxy" ? { web = var.cloudflare } : {}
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
  for_each = local.cf_record

  zone_id = each.value.zone_id
  name    = each.value.hostname
  type    = "A"
  content = local.ipv4[local.lb_node]
  proxied = true
  ttl     = 1
  comment = local.cf_description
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
