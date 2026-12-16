# The linux-lab worker (decision D-405 in moks-cms, Jira KAN-190): the personal GNOME desktop VPS, joined to k3s as a
# dedicated, tainted worker that runs only Lab Jobs. It is not one of local.nodes: Terraform never takes it over,
# reinstalls, renames, cancels or drains it (discover-nodes.sh leaves it out because its display name is "linux-lab").
# Terraform only finds it (../discover-lab-worker.sh, read-only) and, when lab_worker.private_network is true, keeps it
# in the k3s private network so the cluster's own traffic reaches it privately. The join itself is
# ../ansible/linux-lab-worker.yml, run by the manual "Contabo K3s - Linux Lab Worker Management" workflow.
variable "lab_worker" {
  description = "The linux-lab worker: its Kubernetes node name, its exact display name in the Contabo control panel, and whether it is in the k3s private network (adding it needs a restart of the desktop VPS, which its owner approves). null: no lab worker."
  type = object({
    node_name       = string
    display_name    = string
    private_network = bool
  })
  default = null

  validation {
    condition = var.lab_worker == null ? true : (
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.lab_worker.node_name))
      && !startswith(var.lab_worker.display_name, "${var.cluster_name}-")
    && var.lab_worker.display_name != "")
    error_message = "lab_worker.node_name must be a Kubernetes node name, and lab_worker.display_name a non-empty display name that does not start with the cluster's prefix (or discover-nodes.sh would take the server over and reinstall it)."
  }
  validation {
    condition     = var.lab_worker == null ? true : (!var.lab_worker.private_network || var.private_network)
    error_message = "lab_worker.private_network needs private_network = true: there is no k3s private network to join otherwise."
  }
}

data "external" "lab_worker" {
  count = var.lab_worker == null ? 0 : 1

  program = ["bash", "${path.module}/../discover-lab-worker.sh"]
  query = {
    region       = var.region
    display_name = var.lab_worker.display_name
  }

  lifecycle {
    postcondition {
      condition     = self.result.matches == "1"
      error_message = "Exactly one server in the region must have the lab worker's display name; none or several do. Rename it in the Contabo control panel."
    }
    postcondition {
      condition     = self.result.cancelled == "false"
      error_message = "The lab worker's server is cancelled in the Contabo account."
    }
    postcondition {
      condition = !contains([for name, node in local.nodes : tostring(node.instance_id)],
      self.result.instance_id)
      error_message = "The lab worker's server is also one of the k3s nodes Terraform manages: it would be taken over and reinstalled. Give it a display name that discover-nodes.sh leaves out."
    }
  }
}

locals {
  lab_worker_id         = var.lab_worker == null ? null : data.external.lab_worker[0].result.instance_id
  lab_worker_in_network = var.lab_worker == null ? false : var.lab_worker.private_network

  # Its address and prefix in the k3s private network, or null (not in it, or no address from Contabo yet).
  lab_worker_private = local.lab_worker_in_network ? try(one([
    for member in contabo_private_network.k3s[0].instances : {
      ip     = member.private_ip_config[0].v4[0].ip
      prefix = tostring(member.private_ip_config[0].v4[0].netmask_cidr)
    } if tostring(member.instance_id) == local.lab_worker_id
  ]), null) : null
  lab_worker_private_ip = try(local.lab_worker_private.ip, null)
}

output "lab_worker" {
  description = "The linux-lab worker: its node name, Contabo instance id, status, data center and (when in the private network) private IPv4. null without one."
  value = var.lab_worker == null ? null : {
    node_name       = var.lab_worker.node_name
    instance_id     = local.lab_worker_id
    status          = data.external.lab_worker[0].result.status
    data_center     = data.external.lab_worker[0].result.data_center
    private_network = var.lab_worker.private_network
    private_ip      = local.lab_worker_private_ip
  }
}
