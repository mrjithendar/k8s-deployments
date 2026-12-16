# A Contabo private network for the k3s nodes (var.private_network): the cluster's own traffic (API, kubelet, flannel's
# VXLAN) then runs over it instead of the internet. Terraform owns the network and keeps every k3s node in
# it, new ones included. A server gets its private network card at a restart: ../ansible/private-network.yml restarts
# a node that has none yet and gives the card its address. Contabo places a network in one data center of the region,
# so every node has to be there too.
resource "contabo_private_network" "k3s" {
  count = var.private_network ? 1 : 0

  name        = "${var.cluster_name}-k3s"
  description = local.cf_description
  region      = var.region
  # The linux-lab worker joins with var.lab_worker.private_network (lab_worker.tf): it is never one of local.nodes.
  instance_ids = concat(
    [for name, node in local.nodes : tonumber(contabo_instance.node[name].id) if node.role != "lb"],
    local.lab_worker_in_network ? [tonumber(local.lab_worker_id)] : [],
  )

  lifecycle {
    postcondition {
      condition = alltrue([for id in self.instance_ids : anytrue([for member in self.instances :
      member.instance_id == id && length(try(member.private_ip_config[0].v4, [])) > 0])])
      error_message = "Contabo has not given every k3s node an address in the private network. A server outside the network's data center cannot join it: see the member errors in the Contabo control panel."
    }
  }
}

locals {
  # k3s node name => its private IPv4, prefix length and Contabo's status for it in the network (null until Contabo
  # reports one). The status says what the server still needs: "restart" (a restart adds its card), "reinstall"
  # (only a reinstall does), "ok".
  private_ip = var.private_network ? {
    for name, node in local.nodes : name => try(one([
      for member in contabo_private_network.k3s[0].instances : {
        ip     = member.private_ip_config[0].v4[0].ip
        prefix = member.private_ip_config[0].v4[0].netmask_cidr
        status = member.status
      } if tostring(member.instance_id) == contabo_instance.node[name].id
    ]), null) if node.role != "lb"
  } : {}
}
