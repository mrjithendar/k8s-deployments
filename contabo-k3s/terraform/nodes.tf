# The SSH key every new server gets for var.ssh_user. Contabo keeps public keys as "secrets" and installs them when a
# server is installed.
resource "contabo_secret" "ssh" {
  name  = "${var.cluster_name}-k3s"
  type  = "ssh"
  value = var.ssh_public_key
}

# One Contabo VPS per node, ordered on the account's payment method. Destroying one CANCELS it: Contabo keeps it
# running, and billed, until its contract ends, which is why ../ansible/drain-removed.yml takes k3s off it first.
resource "contabo_instance" "node" {
  for_each = var.nodes

  display_name         = "${var.cluster_name}-${each.key}"
  product_id           = each.value.plan
  region               = var.region
  period               = var.period
  image_id             = var.image_id
  default_user         = var.ssh_user
  ssh_keys             = [tonumber(contabo_secret.ssh.id)]
  existing_instance_id = each.value.instance_id

  lifecycle {
    # Contabo REINSTALLS (wipes) a server when its image, keys or default user change, and cannot change its plan,
    # region or term in place. So these only apply when a server is created; the check below reports any drift.
    ignore_changes = [image_id, ssh_keys, default_user, product_id, region, period, existing_instance_id]
  }
}

locals {
  ipv4 = { for name in keys(var.nodes) : name => contabo_instance.node[name].ip_config[0].v4[0].ip }
}

# A warning, not an error: editing a node's plan changes nothing on an existing server. Only ordered servers are
# compared (one taken over has whatever plan it was bought with). The region cannot be compared: the provider does not
# read it back, so the state only repeats the configuration.
check "servers_match_nodes_file" {
  assert {
    condition = alltrue([for name, node in var.nodes :
    node.instance_id != null || contabo_instance.node[name].product_id == node.plan])
    error_message = "A server's plan differs from nodes.auto.tfvars. Contabo cannot change it in place, so nothing was changed: run the Create Contabo k3s workflow with the node's name in \"replace\" to rebuild it."
  }
}
