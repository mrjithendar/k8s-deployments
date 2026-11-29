# OVHcloud Load Balancer (IP Load Balancing) in front of the workers: one public address, TCP on 80 and 443, health
# checks, and the PROXY protocol header the repository's gateway expects. Not the Public Cloud Load Balancer, which
# needs a private network that VPS do not have. Only when var.load_balancer is set; ordered and billed monthly.
locals {
  load_balancer = var.load_balancer == null ? {} : { edge = var.load_balancer }
  lb_listeners  = var.load_balancer == null ? {} : { http = 80, https = 443 }
  workers       = [for name, node in var.nodes : name if node.role == "agent"]
  # One farm server per worker and listener.
  lb_backends = {
    for pair in setproduct(keys(local.lb_listeners), local.workers) : "${pair[1]}-${pair[0]}" => {
      listener = pair[0]
      node     = pair[1]
    }
  }
}

resource "ovh_iploadbalancing" "edge" {
  for_each = local.load_balancer

  # No ovh_subsidiary on purpose: this resource's list of accepted values lacks "IN" (provider 2.26.0). Left out, the
  # provider reads the account's own from /me when ordering, unchecked.
  display_name = "${var.cluster_name}-edge"

  plan {
    duration     = "P1M"
    plan_code    = each.value.plan
    pricing_mode = "default"
  }

  # The location is a mandatory option of the order and carries the monthly price.
  plan_option {
    duration     = "P1M"
    plan_code    = "iplb-zone-${trimprefix(each.value.plan, "iplb-")}-${each.value.zone}"
    pricing_mode = "default"
  }
}

resource "ovh_iploadbalancing_tcp_farm" "edge" {
  for_each = local.lb_listeners

  service_name = ovh_iploadbalancing.edge["edge"].service_name
  display_name = "${var.cluster_name}-${each.key}"
  port         = each.value
  zone         = "all"

  probe {
    type     = "tcp"
    interval = 30
  }
}

resource "ovh_iploadbalancing_tcp_farm_server" "worker" {
  for_each = local.lb_backends

  service_name           = ovh_iploadbalancing.edge["edge"].service_name
  farm_id                = ovh_iploadbalancing_tcp_farm.edge[each.value.listener].id
  display_name           = each.key
  address                = local.ipv4[each.value.node]
  port                   = local.lb_listeners[each.value.listener]
  status                 = "active"
  probe                  = true
  proxy_protocol_version = local.load_balancer["edge"].proxy_protocol ? "v2" : null
}

resource "ovh_iploadbalancing_tcp_frontend" "edge" {
  for_each = local.lb_listeners

  service_name    = ovh_iploadbalancing.edge["edge"].service_name
  display_name    = "${var.cluster_name}-${each.key}"
  port            = tostring(each.value)
  zone            = "all"
  default_farm_id = ovh_iploadbalancing_tcp_farm.edge[each.key].id
}

# Changes to farms, servers and frontends take effect only after a refresh: any change to them replaces this.
resource "ovh_iploadbalancing_refresh" "edge" {
  for_each = local.load_balancer

  service_name = ovh_iploadbalancing.edge[each.key].service_name
  keepers = [
    jsonencode(ovh_iploadbalancing_tcp_farm.edge),
    jsonencode(ovh_iploadbalancing_tcp_farm_server.worker),
    jsonencode(ovh_iploadbalancing_tcp_frontend.edge),
  ]
}

# The addresses the load balancer connects to the workers from.
data "ovh_iploadbalancing_nat_ips" "edge" {
  for_each = local.load_balancer

  service_name = ovh_iploadbalancing.edge[each.key].service_name
}
