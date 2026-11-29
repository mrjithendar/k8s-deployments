output "nodes" {
  description = "Each node's role, OVHcloud service name and public IPv4."
  value = { for name, node in var.nodes : name => {
    role         = node.role
    service_name = ovh_vps.node[name].service_name
    ipv4         = local.ipv4[name]
  } }
}

output "worker_ips" {
  description = "Public IPv4 of every worker: what DNS records point at when there is no load balancer."
  value       = [for name, node in var.nodes : local.ipv4[name] if node.role == "agent"]
}

output "load_balancer_ip" {
  description = "Public IPv4 of the OVHcloud Load Balancer (null without one): what DNS records point at."
  value       = one([for lb in ovh_iploadbalancing.edge : lb.ipv4])
}

output "load_balancer_source_ips" {
  description = "Addresses the load balancer connects from: the only ones that should reach the gateway on the workers."
  value       = flatten([for lb in data.ovh_iploadbalancing_nat_ips.edge : [for nat in lb.nat_ips : nat.ip]])
}
