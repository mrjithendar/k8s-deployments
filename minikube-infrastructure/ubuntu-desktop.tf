# Ubuntu 24.04 desktop over RDP on the GUI node (worker-4 on the Contabo cluster: node label moks.io/gui=true,
# contabo-k3s/terraform/nodes.auto.tfvars). Chart and image: deploy/minikube/ubuntu-desktop; how to connect, back up
# and restore: docs/contabo-worker-4-desktop.md. Only where var.ubuntu_desktop is set, which holds the owner's numbers.
#
# A helm_release like the other infrastructure charts here, not an Argo CD Application: it is part of the cluster
# (a node's purpose, its firewall rule, its PriorityClass), it is applied with the cluster by create-contabo-k3s.yml,
# and its values come from Terraform (the owner's numbers, the allow-list file) and are checked at plan time.
#
# Pod Security "baseline": the container runs its login service as root with a few capabilities, all of them allowed
# by baseline; never privileged. Not in the mesh: RDP is TLS end to end and the desktop calls nothing in the cluster.
locals {
  rdp_allowlist_file = coalesce(var.rdp_allowlist_file, "${path.module}/../contabo-k3s/rdp-allowed-ips.txt")
  # One address or network per line, text after # a comment; a bare address is a /32.
  rdp_allowlist_entries = fileexists(local.rdp_allowlist_file) ? compact([
    for line in split("\n", file(local.rdp_allowlist_file)) : trimspace(split("#", line)[0])
  ]) : []
  rdp_allowed_cidrs = [for entry in local.rdp_allowlist_entries : strcontains(entry, "/") ? entry : "${entry}/32"]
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
  count     = var.ubuntu_desktop != null ? 1 : 0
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
    rdp           = { allowedCidrs = local.rdp_allowed_cidrs }
  })]

  # Not wait: the pod cannot start before the password Secret exists (ubuntu-desktop-password.yml), and a desktop that
  # is not up yet must not fail the cluster's apply.
  wait    = false
  timeout = var.helm_timeout

  lifecycle {
    precondition {
      condition = alltrue([
        for cidr in local.rdp_allowed_cidrs : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$", cidr))
        && can(cidrsubnet(cidr, 0, 0)) && try(cidrsubnet(cidr, 0, 0) == cidr && tonumber(split("/", cidr)[1]) >= 16, false)
      ])
      error_message = "${local.rdp_allowlist_file}: each entry must be an IPv4 address or network of /16 or narrower, written as its network address (198.51.100.0/24, not 198.51.100.7/24)."
    }
    precondition {
      condition     = length(local.rdp_allowed_cidrs) <= 200
      error_message = "${local.rdp_allowlist_file}: at most 200 entries."
    }
  }

  depends_on = [helm_release.gatekeeper_constraints, helm_release.local_path_provisioner]
}
