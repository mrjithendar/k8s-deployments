# The nodes are the servers in the Contabo account, read at every plan: each one in var.region, not cancelled, whose
# plan var.plans maps to a role, unless its display name in the control panel keeps it out (../discover-nodes.sh has
# the rules). The Contabo provider has no data source that lists servers, so this one asks the API through that script,
# with the provider's CNTB_* credentials.
data "external" "servers" {
  program = ["bash", "${path.module}/../discover-nodes.sh"]
  query = {
    cluster = var.cluster_name
    region  = var.region
    plans   = jsonencode(var.plans)
  }

  lifecycle {
    postcondition {
      condition     = length([for node in values(self.result) : node if jsondecode(node).role == "server"]) == 1
      error_message = "Found ${length([for node in values(self.result) : node if jsondecode(node).role == "server"])} server(s) in ${var.region} with a control-plane plan (${join(", ", [for plan, role in var.plans : plan if role == "server"])}); there must be exactly one. Buy one in the Contabo control panel, or give the extra ones a display name there that does not start with \"${var.cluster_name}-\"."
    }
    postcondition {
      condition     = length([for node in values(self.result) : node if jsondecode(node).role == "lb"]) <= 1
      error_message = "Found more than one server in ${var.region} with an \"lb\" plan; there can be one at most."
    }
    postcondition {
      condition     = var.load_balancer != "haproxy" || anytrue([for node in values(self.result) : jsondecode(node).role == "lb"])
      error_message = "load_balancer = \"haproxy\" needs a server for HAProxy: a plan with role \"lb\" in plans, and one such server bought in ${var.region}."
    }
  }
}

locals {
  # Node name (the Kubernetes node name of k3s nodes) => { instance_id, role }.
  nodes = { for name, node in data.external.servers.result : name => jsondecode(node) }
}

# The SSH key every server gets for var.ssh_user when it is taken over. Contabo keeps public keys as "secrets".
resource "contabo_secret" "ssh" {
  name  = "${var.cluster_name}-k3s"
  type  = "ssh"
  value = var.ssh_public_key
}

# Each node's server, bought in the control panel. Terraform takes a new one over and REINSTALLS it with var.image_id
# and the key, and writes "<cluster_name>-<node name>" into its display name, which keeps its node name from then on.
# Destroying one CANCELS it: Contabo keeps it running, and billed, until its contract ends, which is why
# ../ansible/drain-removed.yml takes k3s off it first.
resource "contabo_instance" "node" {
  for_each = local.nodes

  display_name         = "${var.cluster_name}-${each.key}"
  region               = var.region
  image_id             = var.image_id
  default_user         = var.ssh_user
  ssh_keys             = [tonumber(contabo_secret.ssh.id)]
  existing_instance_id = each.value.instance_id

  lifecycle {
    # Contabo REINSTALLS (wipes) a server when its image, keys or default user change, and cannot change its plan,
    # region or term in place. So these only apply when a server is taken over.
    ignore_changes = [image_id, ssh_keys, default_user, product_id, region, period, existing_instance_id]

    # A node name always means the same server. Terraform would not notice another server behind a name it knows
    # (existing_instance_id is ignored above), and would leave the new one out.
    postcondition {
      condition     = self.id == each.value.instance_id
      error_message = "Node ${each.key} is now another server than the one in the state: the server that had this name left the cluster in this same run (its display name changed in the control panel). Let that removal run first: give the new server a display name that does not start with \"${var.cluster_name}-\", apply, then clear the name and apply again."
    }
  }
}

locals {
  ipv4 = { for name in keys(local.nodes) : name => contabo_instance.node[name].ip_config[0].v4[0].ip }
}
