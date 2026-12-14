# qemu user emulation for arm64 on every node (owner 2026-12-14, KAN-110): DaemonSet binfmt registers qemu's handlers
# with each node's kernel (binfmt_misc) once at pod start, then sleeps in an arm64 busybox (so the pod is Running only
# where arm64 really runs). The lab's failover layer `qemu` (moks-cms D-264) then runs the lab image's arm64 build on
# an amd64 node. Chart and values: deploy/minikube/binfmt. Only on clusters that set var.binfmt (contabo-k3s.tfvars).
#
# The installer is privileged: Gatekeeper exempts exactly its image in exactly this namespace
# (gatekeeper/constraints/values.yaml, privilegedContainers.exemption), so the constraints go first. Pod Security
# `privileged` for the same reason. Not in the mesh: it serves nothing and calls nothing.
resource "kubernetes_namespace_v1" "binfmt" {
  count = var.binfmt ? 1 : 0
  metadata {
    name = "binfmt"
    labels = {
      "app.kubernetes.io/part-of"          = "minikube-infrastructure"
      "pod-security.kubernetes.io/enforce" = "privileged"
    }
  }
}

resource "helm_release" "binfmt" {
  count     = var.binfmt ? 1 : 0
  name      = "binfmt"
  namespace = kubernetes_namespace_v1.binfmt[0].metadata[0].name
  chart     = "${local.minikube}/binfmt"
  values    = [local.chart_checksum["binfmt"]]

  wait    = true
  timeout = var.helm_timeout

  depends_on = [helm_release.gatekeeper_constraints]
}
