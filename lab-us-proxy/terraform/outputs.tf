output "proxy_server" {
  description = "The proxy for LAB_BROWSER_PROXY_SERVER."
  value       = "http://${oci_core_public_ip.proxy.ip_address}:3128"
  sensitive   = true
}

output "proxy_user" {
  value = var.proxy_user
}

output "proxy_password" {
  value     = random_password.proxy.result
  sensitive = true
}

output "allowed_nodes" {
  description = "How many cluster node addresses may reach the proxy."
  value       = length(local.node_ips)
}

output "cluster_master" {
  description = "The cluster's control-plane node (public IPv4), for the workflow's SSH: its check of the proxy and its tunnel to the API."
  value       = one([for node in values(data.terraform_remote_state.cluster.outputs.nodes) : node.ipv4 if node.role == "server"])
  sensitive   = true
}

output "node_ips" {
  description = "The cluster nodes' public IPv4 (the proxy's allowed clients), for masking in the workflow's logs."
  value       = local.node_ips
  sensitive   = true
}

output "shape" {
  description = "The VM's shape, so the scheduled check repairs it with the same one."
  value       = var.shape
}

output "boot_volume_gbs" {
  value = var.boot_volume_gbs
}
