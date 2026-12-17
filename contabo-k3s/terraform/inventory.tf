# The Ansible inventory, kept in this state: ../ansible/terraform_provider.yml (cloud.terraform.terraform_provider) reads
# these resources, so there is no hosts file. Groups are the ones k3s-ansible expects (k3s_cluster > server, agent),
# plus lb for the HAProxy server, which is not in the cluster.
locals {
  # With var.private_network, nodes reach each other on their private addresses, and pod traffic between nodes runs
  # over flannel's default VXLAN, as on mk4 (the mesh's own traffic is mTLS anyway). Without it, on their public
  # addresses, inside flannel's WireGuard tunnels. --node-external-ip keeps the public address known to Kubernetes
  # (the edge's HAProxy listens there on 80/443). --node-name makes the Kubernetes node name the key in local.nodes
  # (the server's hostname is vmiNNNNNN), which ../ansible/drain-removed.yml relies on. Switching between the two:
  # ../ansible/flannel-backend.yml.
  k3s_args = { for name, node in local.nodes : name => join(" ", concat(
    ["--node-name=${name}", "--node-external-ip=${local.ipv4[name]}"],
    var.private_network ? ["--node-ip=${local.private_ip[name].ip}"] : [],
    # var.node_labels (nodes.auto.tfvars): worker-4's moks.io/gui=true, which the desktop chart selects. k3s applies them
    # when the node registers only.
    [for key, value in lookup(var.node_labels, name, {}) : "--node-label=${key}=${value}"],
    node.role == "server" ? concat(
      ["--tls-san=${local.ipv4[name]}"],
      var.private_network ? ["--tls-san=${local.private_ip[name].ip}"] : [
        "--flannel-backend=wireguard-native",
        "--flannel-external-ip",
      ],
      [
        # Keep workloads off the small control-plane node.
        "--node-taint=CriticalAddonsOnly=true:NoExecute",
        # The stack of ../../minikube-infrastructure installs its own local-path storage (same name, Retain) and edge: the
        # Istio gateway's NodePorts behind HAProxy on each worker (../ansible/edge.yml) instead of Traefik and ServiceLB.
        # k3s's metrics-server stays; the stack installs none here (vars/contabo-k3s.tfvars: metrics_server = false).
        "--disable=traefik",
        "--disable=servicelb",
        "--disable=local-storage",
      ],
    ) : [],
  )) if node.role != "lb" }
}

# A warning, not an error: worker-4's labels are in nodes.auto.tfvars before the server is bought or found, and the plan
# that takes it over must still run. The name a new server gets is the lowest free one (../discover-nodes.sh), so this
# says when the labels would land nowhere.
check "node_labels_name_k3s_nodes" {
  assert {
    condition     = alltrue([for name in keys(var.node_labels) : contains(keys(local.k3s_args), name)])
    error_message = "node_labels names ${join(", ", [for name in keys(var.node_labels) : name if !contains(keys(local.k3s_args), name)])}, which is not a k3s node in this plan: those labels are not set anywhere."
  }
}

resource "ansible_host" "node" {
  for_each = local.nodes

  name   = each.key
  groups = [each.value.role]
  # Host variables override ../ansible/group_vars: each node needs its own name and address. contabo_instance_id lets
  # ../ansible/private-network.yml restart a server; private_ip and private_prefix are its address in the network, and
  # private_network_status what Contabo says it still needs to get its card there.
  variables = merge(
    {
      ansible_host        = local.ipv4[each.key]
      ansible_user        = var.ssh_user
      contabo_instance_id = contabo_instance.node[each.key].id
    },
    var.private_network && each.value.role != "lb" ? tomap({
      private_ip             = local.private_ip[each.key].ip
      private_prefix         = tostring(local.private_ip[each.key].prefix)
      private_network_status = local.private_ip[each.key].status
    }) : tomap({}),
    each.value.role == "lb" ? tomap({}) : tomap({
      (each.value.role == "server" ? "extra_server_args" : "extra_agent_args") = local.k3s_args[each.key]
    }),
  )
}

resource "ansible_group" "k3s_cluster" {
  name     = "k3s_cluster"
  children = ["server", "agent"]
  # The linux-lab worker (lab_worker.tf) is not a host here: ../ansible/linux-lab-worker.yml reaches it through
  # inventory/linux-lab.yml. The cluster's playbooks only need to know it: prepare.yml lets its private address
  # through every node's firewall, drain-removed.yml never drains or deletes it; linux-lab-worker.yml gives its card
  # the private address and prefix, and restarts it through Contabo by its instance id (owner-approved action only).
  variables = var.lab_worker == null ? tomap({}) : merge(
    tomap({ lab_worker_node_name = var.lab_worker.node_name, lab_worker_instance_id = local.lab_worker_id }),
    local.lab_worker_private == null ? tomap({}) : tomap({
      lab_worker_private_ip     = local.lab_worker_private.ip
      lab_worker_private_prefix = local.lab_worker_private.prefix
    }),
  )
}
