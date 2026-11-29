output "nodes" {
  description = "Each node's role, OVHcloud service name and public IPv4."
  value = { for name, node in var.nodes : name => {
    role         = node.role
    service_name = ovh_vps.node[name].service_name
    ipv4         = local.ipv4[name]
  } }
}

output "worker_ips" {
  description = "Public IPv4 of every worker: the addresses to put behind the DNS records or a load balancer."
  value       = [for name, node in var.nodes : local.ipv4[name] if node.role == "agent"]
}
