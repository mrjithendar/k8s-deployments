# The desktop's tool cache (KAN-255): the Lab tool cache that ran in namespace jithendar (lab-tool-cache, retired with
# the Lab pods), moved next to the desktop as `tool-cache` in namespace ubuntu-desktop and pinned to the GUI node
# (worker-4 on the Contabo cluster). Chart: deploy/minikube/ubuntu-desktop-tool-cache; its data, R2 copy and checks:
# "Ubuntu Desktop - Tool cache" (.github/workflows/ubuntu-desktop-tool-cache.yml); docs/contabo-worker-4-desktop.md,
# Tool cache. Only where var.ubuntu_desktop is set, on the desktop's own node.
#
# Same namespace as the desktop and, like it, not in the mesh (the namespace has no sidecar injection). Its R2 keys are a
# Secret the workflow creates (tool-cache-r2), never a value here, so they stay out of Terraform's state; without it the
# cache runs with no R2 copy. The volume is local-path on that node: helm.sh/resource-policy keep holds it when the
# release goes, and the volume's reclaim policy is Retain.
resource "helm_release" "ubuntu_desktop_tool_cache" {
  count     = var.ubuntu_desktop != null ? 1 : 0
  name      = "ubuntu-desktop-tool-cache"
  namespace = kubernetes_namespace_v1.ubuntu_desktop[0].metadata[0].name
  chart     = "${local.minikube}/ubuntu-desktop-tool-cache"
  values = [local.chart_checksum["ubuntu-desktop-tool-cache"], yamlencode({
    node   = var.ubuntu_desktop.node
    egress = { nodeAddresses = local.ubuntu_desktop_node_addresses }
  })]

  # The pod waits for its volume on the node (WaitForFirstConsumer), then pulls the Lab image: a slow pull or a node
  # that is busy must not fail the cluster's apply. "Ubuntu Desktop - Tool cache" status and verify check it.
  wait    = false
  timeout = var.helm_timeout

  depends_on = [helm_release.gatekeeper_constraints, helm_release.local_path_provisioner]
}
