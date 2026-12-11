# The Ansible inventory, kept in this state: ../ansible/oci_terraform_provider.yml reads it, together with the Contabo
# cluster's (../../contabo-k3s/ansible/terraform_provider.yml), so the OCI nodes are workers (group agent) of that
# cluster, plus group oci.
#
# The Contabo nodes talk over their private network, with flannel's VXLAN. An OCI node is not in that network: it gets
# a WireGuard link to every Contabo node (../ansible/wireguard.yml), its k3s address is its address on that link
# (--node-ip), and it reaches the Contabo nodes on their private addresses through it. Flannel's VXLAN then runs inside
# WireGuard, and nothing changes for the Contabo nodes' own traffic.
#
# node.jithendar.com/provider=oci keeps ../../contabo-k3s/ansible/drain-removed.yml from draining these nodes: they are
# not in the Contabo account, so the Contabo reconcile would otherwise take them for removed workers.
locals {
  wireguard_ip = { for name, node in var.instances : name => cidrhost(var.wireguard_cidr, node.wireguard_host) }

  k3s_args = { for name, node in var.instances : name => join(" ", concat(
    [
      "--node-name=${name}",
      "--node-ip=${local.wireguard_ip[name]}",
      "--node-external-ip=${oci_core_instance.node[name].public_ip}",
      "--node-label=node.jithendar.com/provider=oci",
      "--node-label=topology.kubernetes.io/region=${var.region}",
    ],
    [for key, value in node.labels : "--node-label=${key}=${value}"],
    [for taint in node.taints : "--node-taint=${taint}"],
  )) }
}

resource "ansible_host" "node" {
  for_each = var.instances

  name   = each.key
  groups = ["agent", "oci"]
  variables = {
    ansible_host     = oci_core_instance.node[each.key].public_ip
    ansible_user     = "ubuntu"
    oci_instance_id  = oci_core_instance.node[each.key].id
    wireguard_ip     = local.wireguard_ip[each.key]
    wireguard_cidr   = var.wireguard_cidr
    wireguard_port   = tostring(var.wireguard_port)
    extra_agent_args = local.k3s_args[each.key]
    # The block volume's device, or "" without one (../ansible/prepare-oci.yml mounts it).
    data_device = try(oci_core_volume_attachment.data[each.key].device, "")
  }
}
