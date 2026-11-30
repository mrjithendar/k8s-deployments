output "nodes" {
  description = "Each node's role, Contabo instance id, public IPv4 and (with var.private_network) private IPv4."
  value = { for name, node in var.nodes : name => {
    role        = node.role
    instance_id = contabo_instance.node[name].id
    ipv4        = local.ipv4[name]
    private_ip  = try(local.private_ip[name].ip, null)
  } }
}

output "worker_ips" {
  description = "Public IPv4 of every worker (ServiceLB serves 80/443 there): the load balancer's backends."
  value       = [for name in local.workers : local.ipv4[name]]
}

output "load_balancer_ip" {
  description = "Public IPv4 of the HAProxy server (role lb), or null without one."
  value       = local.lb_node == null ? null : local.ipv4[local.lb_node]
}

output "web" {
  description = "Which load balancer is active, and the hostname Terraform points at it (null without var.cloudflare)."
  value = {
    load_balancer = var.load_balancer
    hostname      = try(var.cloudflare.hostname, null)
  }
}
