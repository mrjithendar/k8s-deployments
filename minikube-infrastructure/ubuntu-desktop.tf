# Ubuntu 24.04 desktop over RDP on the GUI node (worker-4 on the Contabo cluster: node label moks.io/gui=true,
# contabo-k3s/terraform/nodes.auto.tfvars). Chart and image: deploy/minikube/ubuntu-desktop; how to connect, back up
# and restore: docs/contabo-worker-4-desktop.md. Only where var.ubuntu_desktop is set, which holds the owner's numbers.
#
# A helm_release like the other infrastructure charts here, not an Argo CD Application: it is part of the cluster
# (a node's purpose, its firewall rule, its PriorityClass), it is applied with the cluster by create-contabo-k3s.yml,
# and its values come from Terraform (the owner's numbers, the allow-list secret) and are checked at plan time.
#
# Pod Security "baseline": the container runs its login service as root with a few capabilities, all of them allowed
# by baseline; never privileged. Not in the mesh: RDP is TLS end to end and the desktop calls nothing in the cluster.
# The RDP allow-list is personal (home and office addresses), so it is not in this public repository: it comes from
# GitHub secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS of environment contabo-k3s (create-contabo-k3s.yml), and the variable
# is sensitive, so plans and logs show "(sensitive value)" for it. It still reaches Terraform's state and the Helm
# release's Secret in the cluster, both readable only by the cluster's administrators (docs/contabo-worker-4-desktop.md).
locals {
  # The chart refuses to render without the image digest, which the digest PR from "Build Ubuntu desktop image" sets.
  # Until it is set, the desktop's release waits and the rest of the apply goes ahead; the namespace already exists, so
  # the password can be set first.
  ubuntu_desktop_digest = coalesce(var.ubuntu_desktop_image_digest, yamldecode(file("${local.minikube}/ubuntu-desktop/values.yaml")).image.digest, "none")
  ubuntu_desktop_ready  = var.ubuntu_desktop != null && local.ubuntu_desktop_digest != "none"
  # A bare address is a /32.
  rdp_allowed_cidrs = [for entry in var.ubuntu_desktop_rdp_allowed_cidrs : strcontains(entry, "/") ? entry : "${entry}/32"]
  # The nodes' public addresses (k3s --node-external-ip, contabo-k3s/terraform/inventory.tf), as /32s the desktop may not
  # reach: the chart already keeps it off the private ranges, but ufw lets pod traffic in to every port of a node on
  # any of its addresses, the public one too (kubelet, the API server, NodePorts). Read at plan time, so a node added
  # later is covered from the next apply.
  ubuntu_desktop_node_addresses = var.ubuntu_desktop == null ? [] : sort(distinct([
    for address in flatten([for node in data.kubernetes_nodes.ubuntu_desktop[0].nodes : flatten([
      for status in node.status : [for entry in status.addresses : entry.address if entry.type == "ExternalIP"]
    ])]) : "${address}/32" if can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", address))
  ]))
}

# Every node, for its public address above (only where the desktop is set).
data "kubernetes_nodes" "ubuntu_desktop" {
  count = var.ubuntu_desktop != null ? 1 : 0
}

resource "kubernetes_namespace_v1" "ubuntu_desktop" {
  count = var.ubuntu_desktop != null ? 1 : 0
  metadata {
    name = "ubuntu-desktop"
    labels = {
      "app.kubernetes.io/part-of"          = "minikube-infrastructure"
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/warn"    = "baseline"
      "istio-injection"                    = "disabled"
    }
  }
}

resource "helm_release" "ubuntu_desktop" {
  count     = local.ubuntu_desktop_ready ? 1 : 0
  name      = "ubuntu-desktop"
  namespace = kubernetes_namespace_v1.ubuntu_desktop[0].metadata[0].name
  chart     = "${local.minikube}/ubuntu-desktop"
  values = [local.chart_checksum["ubuntu-desktop"], yamlencode({
    resources = {
      requests = { cpu = var.ubuntu_desktop.cpu_request, memory = var.ubuntu_desktop.memory_request }
      limits   = { cpu = var.ubuntu_desktop.cpu_limit, memory = var.ubuntu_desktop.memory_limit }
    }
    priorityClass = { value = var.ubuntu_desktop.priority }
    shmSize       = var.ubuntu_desktop.shm_size
    node          = var.ubuntu_desktop.node
    }),
    # Its own document, so only the allow-list is hidden in plans, not the numbers above.
    yamlencode({ rdp = { allowedCidrs = local.rdp_allowed_cidrs, disabled = var.ubuntu_desktop_rdp_disabled } }),
    yamlencode({ egress = { nodeAddresses = local.ubuntu_desktop_node_addresses } }),
  ]

  # Not wait: the pod cannot start before the password Secret exists ("Ubuntu Desktop - Management", set-password),
  # and a desktop that is not up yet must not fail the cluster's apply. create-contabo-k3s.yml checks the rollout
  # itself after the apply and reports the desktop's state in its own step.
  wait    = false
  timeout = var.helm_timeout

  lifecycle {
    precondition {
      condition = alltrue([
        for cidr in local.rdp_allowed_cidrs : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$", cidr))
        && can(cidrsubnet(cidr, 0, 0)) && try(cidrsubnet(cidr, 0, 0) == cidr && tonumber(split("/", cidr)[1]) >= 16, false)
      ])
      error_message = "UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS: each entry must be an IPv4 address or network of /16 or narrower, written as its network address (a /24 must end in .0). The entries are not printed: they are sensitive."
    }
    precondition {
      condition     = !var.ubuntu_desktop_rdp_disabled || length(local.rdp_allowed_cidrs) == 0
      error_message = "ubuntu_desktop_rdp_disabled is true but the RDP allow-list has entries: direct RDP is either off or open to a list."
    }
    precondition {
      condition     = length(local.rdp_allowed_cidrs) <= 200
      error_message = "UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS: at most 200 entries."
    }
  }

  # istio_edge: the gateway (its port 3389) and the Istio kinds that gateway.yaml uses.
  depends_on = [helm_release.gatekeeper_constraints, helm_release.local_path_provisioner, helm_release.istio_edge]
}
