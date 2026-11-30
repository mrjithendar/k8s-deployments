# The Ansible inventory, kept in this state: ../ansible/terraform_provider.yml (cloud.terraform.terraform_provider) reads
# these resources, so there is no hosts file. Groups are the ones k3s-ansible expects (k3s_cluster > server, agent),
# plus lb for the HAProxy server, which is not in the cluster.
locals {
  # No private network (Contabo sells one as an add-on): nodes reach each other on their public addresses, with pod
  # traffic inside flannel's WireGuard tunnels. --node-name makes the Kubernetes node name the key in var.nodes (the
  # server's hostname is vmiNNNNNN), which ../ansible/drain-removed.yml relies on.
  k3s_args = { for name, node in var.nodes : name => join(" ", concat(
    ["--node-name=${name}", "--node-external-ip=${local.ipv4[name]}"],
    node.role == "server" ? [
      "--tls-san=${local.ipv4[name]}",
      "--flannel-backend=wireguard-native",
      "--flannel-external-ip",
      # Keep workloads off the small control-plane node.
      "--node-taint=CriticalAddonsOnly=true:NoExecute",
      # This repository installs its own edge; k3s's ServiceLB stays on and publishes it on every worker's 80/443.
      "--disable=traefik",
      ] : [
      # Once any node has this label, ServiceLB runs on labelled nodes only: the workers, not the control plane.
      "--node-label=svccontroller.k3s.cattle.io/enablelb=true",
    ],
  )) if node.role != "lb" }
}

resource "ansible_host" "node" {
  for_each = var.nodes

  name   = each.key
  groups = [each.value.role]
  # Host variables override ../ansible/group_vars: each node needs its own name and address.
  variables = merge(
    { ansible_host = local.ipv4[each.key], ansible_user = var.ssh_user },
    each.value.role == "lb" ? tomap({}) : tomap({
      (each.value.role == "server" ? "extra_server_args" : "extra_agent_args") = local.k3s_args[each.key]
    }),
  )
}

resource "ansible_group" "k3s_cluster" {
  name     = "k3s_cluster"
  children = ["server", "agent"]
}
