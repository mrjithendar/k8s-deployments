output "nodes" {
  description = "Each node's role, Contabo instance id and public IPv4."
  value = { for name, node in var.nodes : name => {
    role        = node.role
    instance_id = contabo_instance.node[name].id
    ipv4        = local.ipv4[name]
  } }
}

output "worker_ips" {
  description = "Public IPv4 of every worker: the addresses DNS records point at (ServiceLB serves 80/443 there)."
  value       = [for name, node in var.nodes : local.ipv4[name] if node.role == "agent"]
}
