data "ovh_me" "account" {}

# One VPS per node. Created through OVHcloud's order workflow (charged to the account's default payment method) and
# deleted through its termination workflow.
resource "ovh_vps" "node" {
  for_each = var.nodes

  display_name   = "${var.cluster_name}-${each.key}"
  ovh_subsidiary = data.ovh_me.account.ovh_subsidiary

  plan = [
    {
      duration     = var.duration
      plan_code    = each.value.plan
      pricing_mode = "default"
      configuration = [
        { label = "vps_datacenter", value = var.datacenter },
        { label = "vps_os", value = var.os },
      ]
    }
  ]

  public_ssh_key = var.ssh_public_key
  image_id       = var.image_id
}

# The resource does not export the addresses; the data source does (IPv4 and IPv6 in one list).
data "ovh_vps" "node" {
  for_each     = var.nodes
  service_name = ovh_vps.node[each.key].service_name
}

locals {
  ipv4 = { for name in keys(var.nodes) : name => [for ip in data.ovh_vps.node[name].ips : ip if !strcontains(ip, ":")][0] }
}
