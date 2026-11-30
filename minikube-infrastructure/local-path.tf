# StorageClass local-path: node-pinned volumes (each PV has nodeAffinity to the node holding its folder). minikube's
# "standard" class has none, so on 8 nodes a rescheduled pod can come up on an empty volume. Stays non-default;
# PostgreSQL (postgres.tf) uses it. Chart vendored from rancher/local-path-provisioner v0.0.37 (no Helm repository
# upstream). Values: deploy/minikube/storage/local-path.yaml.
# Not where k3s runs its own local-storage (var.k3s_bundled_addons): that one already provides StorageClass local-path.
resource "helm_release" "local_path_provisioner" {
  count = contains(var.k3s_bundled_addons, "local-storage") ? 0 : 1

  name             = "local-path-provisioner"
  namespace        = "local-path-storage"
  create_namespace = true
  chart            = "${local.minikube}/storage/local-path-provisioner"
  values           = [file("${local.minikube}/storage/local-path.yaml"), local.chart_checksum["storage/local-path-provisioner"]]

  wait    = true
  timeout = var.helm_timeout
}

moved {
  from = helm_release.local_path_provisioner
  to   = helm_release.local_path_provisioner[0]
}
