# terraform test, with mock providers: no Contabo or Cloudflare access, and nothing ordered.
mock_provider "contabo" {
  mock_resource "contabo_secret" {
    defaults = { id = "4242" }
  }
  mock_resource "contabo_instance" {
    defaults = {
      id = "101"
      ip_config = [{
        v4 = [{ ip = "192.0.2.10", gateway = "192.0.2.1", netmask_cidr = 24 }]
        v6 = []
      }]
    }
  }

  mock_resource "contabo_private_network" {
    defaults = {
      instances = [{
        instance_id       = 101
        name              = "vmi101"
        display_name      = ""
        status            = "ok"
        error_message     = ""
        private_ip_config = [{ v4 = [{ ip = "10.0.0.11", gateway = "10.0.0.1", netmask_cidr = 22 }] }]
      }]
    }
  }
}

mock_provider "cloudflare" {
  mock_resource "cloudflare_load_balancer_monitor" {
    defaults = { id = "monitor-1" }
  }
  mock_resource "cloudflare_load_balancer_pool" {
    defaults = { id = "pool-1" }
  }
}

mock_provider "ansible" {}

# Every variable is set here: terraform test also reads nodes.auto.tfvars, whose real values must not change the tests.
variables {
  nodes = {
    master-1 = { role = "server", plan = "V153" }
    worker-1 = { role = "agent", plan = "V155" }
    worker-2 = { role = "agent", instance_id = "201234567" }
    lb-1     = { role = "lb", plan = "V153" }
  }
  load_balancer   = "haproxy"
  cloudflare      = null
  private_network = false
  region          = "IND"
  period          = 1
  image_id        = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
  ssh_public_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA0000000000000000000000000000000000000000000"
}

run "servers_and_inventory" {
  command = apply

  assert {
    condition = (contabo_instance.node["master-1"].product_id == "V153"
    && contabo_instance.node["worker-1"].product_id == "V155" && contabo_instance.node["lb-1"].product_id == "V153")
    error_message = "Each ordered node gets its own plan."
  }
  assert {
    condition = alltrue([for i in contabo_instance.node : i.region == "IND" && i.period == 1
    && i.default_user == "root" && i.image_id == "d64d5c6c-9dda-4e38-8174-0ee282474d8a"])
    error_message = "Region, term, login and image apply to every server."
  }
  assert {
    condition     = alltrue([for i in contabo_instance.node : i.ssh_keys == tolist([4242])])
    error_message = "Every server gets the SSH key secret."
  }
  assert {
    condition     = contabo_instance.node["worker-2"].existing_instance_id == "201234567"
    error_message = "instance_id takes over a server bought in the control panel."
  }
  assert {
    condition = (ansible_host.node["worker-1"].variables.ansible_host == "192.0.2.10"
    && ansible_host.node["worker-1"].variables.ansible_user == "root")
    error_message = "The inventory has each server's public IPv4 and login."
  }
  assert {
    condition = (strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "enablelb=true")
    && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "enablelb"))
    error_message = "Only workers are labelled for ServiceLB."
  }
  assert {
    condition = (tolist(ansible_host.node["lb-1"].groups) == tolist(["lb"])
    && sort(keys(ansible_host.node["lb-1"].variables)) == tolist(["ansible_host", "ansible_user", "contabo_instance_id"]))
    error_message = "The HAProxy server is in group lb, with no k3s arguments."
  }
  assert {
    condition     = output.worker_ips == ["192.0.2.10", "192.0.2.10"] && output.load_balancer_ip == "192.0.2.10"
    error_message = "worker_ips lists the workers only; load_balancer_ip is the HAProxy server."
  }
  assert {
    condition     = length(cloudflare_dns_record.web) == 0 && length(cloudflare_load_balancer.web) == 0
    error_message = "Without var.cloudflare, Cloudflare is left alone."
  }
}

run "haproxy_with_cloudflare_dns" {
  command = apply
  variables {
    cloudflare = { account_id = "acc", zone_id = "zone", hostname = "apps.example.com" }
  }

  assert {
    condition = (keys(cloudflare_dns_record.web) == ["lb-1"]
      && cloudflare_dns_record.web["lb-1"].name == "apps.example.com"
      && cloudflare_dns_record.web["lb-1"].content == "192.0.2.10" && cloudflare_dns_record.web["lb-1"].proxied
    && length(cloudflare_load_balancer.web) == 0)
    error_message = "haproxy: the hostname is one proxied record for the HAProxy server, and no Cloudflare load balancer."
  }
}

run "private_network" {
  command = apply
  variables {
    private_network = true
  }

  assert {
    condition     = contabo_private_network.k3s[0].instance_ids == toset([101])
    error_message = "The k3s nodes are put in the network (the HAProxy server is not a k3s node)."
  }
  assert {
    condition = (strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-ip=10.0.0.11")
      && strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-external-ip=192.0.2.10")
      && strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--tls-san=10.0.0.11")
    && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--flannel-external-ip"))
    error_message = "k3s runs on the private address (tunnels too), and keeps the public one for ServiceLB."
  }
  assert {
    condition = (ansible_host.node["worker-1"].variables.private_ip == "10.0.0.11"
      && ansible_host.node["worker-1"].variables.private_prefix == "22"
    && !contains(keys(ansible_host.node["lb-1"].variables), "private_ip"))
    error_message = "Ansible gets each k3s node's private address and prefix."
  }
  assert {
    condition     = ansible_host.node["worker-1"].variables.contabo_instance_id == "101"
    error_message = "Ansible gets the instance id, to restart a server through Contabo."
  }
}

run "public_addresses_without_private_network" {
  command = apply

  assert {
    condition = (length(contabo_private_network.k3s) == 0
      && strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--flannel-external-ip")
    && !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-ip"))
    error_message = "Without private_network: no network, and k3s keeps the public addresses."
  }
}

run "round_robin_dns" {
  command = apply
  variables {
    load_balancer = "dns"
    cloudflare    = { account_id = "acc", zone_id = "zone", hostname = "apps.example.com" }
  }

  assert {
    condition = (keys(cloudflare_dns_record.web) == ["worker-1", "worker-2"]
      && alltrue([for r in cloudflare_dns_record.web : r.name == "apps.example.com" && r.type == "A" && r.proxied
    && strcontains(r.comment, "contabo-k3s (Terraform)")]))
    error_message = "dns: one proxied A record per worker for the hostname, marked as made here (the takeover check skips those)."
  }
  assert {
    condition = (length(cloudflare_load_balancer.web) == 0 && length(cloudflare_load_balancer_pool.workers) == 0
    && length(cloudflare_load_balancer_monitor.web) == 0)
    error_message = "dns: no Cloudflare load balancer, pool or monitor (the paid add-on is not needed)."
  }
}

run "round_robin_needs_cloudflare" {
  command = plan
  variables {
    load_balancer = "dns"
  }
  expect_failures = [var.load_balancer]
}

run "cloudflare_load_balancing" {
  command = apply
  variables {
    load_balancer = "cloudflare"
    cloudflare    = { account_id = "acc", zone_id = "zone", hostname = "apps.example.com" }
  }

  assert {
    condition = (cloudflare_load_balancer.web["web"].name == "apps.example.com"
      && cloudflare_load_balancer.web["web"].default_pools == tolist(["pool-1"])
    && cloudflare_load_balancer.web["web"].proxied && length(cloudflare_dns_record.web) == 0)
    error_message = "cloudflare: a proxied Cloudflare load balancer for the hostname, and no record for HAProxy."
  }
  assert {
    condition = (
      [for o in cloudflare_load_balancer_pool.workers["web"].origins : o.name] == ["worker-1", "worker-2"]
      && cloudflare_load_balancer_monitor.web["web"].type == "tcp" && cloudflare_load_balancer_monitor.web["web"].port == 443
    )
    error_message = "The pool holds the workers, checked over TCP 443."
  }
  assert {
    condition     = cloudflare_load_balancer_pool.workers["web"].check_regions == tolist(["SAS"])
    error_message = "Health checks run from the one Cloudflare region nearest the servers (IND: SAS)."
  }
}

run "haproxy_needs_an_lb_node" {
  command = plan
  variables {
    nodes = {
      master-1 = { role = "server", plan = "V153" }
      worker-1 = { role = "agent", plan = "V155" }
    }
  }
  expect_failures = [var.load_balancer]
}

run "cloudflare_needs_its_settings" {
  command = plan
  variables {
    load_balancer = "cloudflare"
  }
  expect_failures = [var.load_balancer]
}

run "placeholder_instance_id_is_refused" {
  command = plan
  variables {
    nodes = {
      master-1 = { role = "server", plan = "V153" }
      worker-1 = { role = "agent", instance_id = "TODO" }
      lb-1     = { role = "lb", plan = "V153" }
    }
  }
  expect_failures = [var.nodes]
}

run "server_name_is_not_an_instance_id" {
  command = plan
  variables {
    nodes = {
      master-1 = { role = "server", plan = "V153" }
      worker-1 = { role = "agent", instance_id = "vmi1234567" }
      lb-1     = { role = "lb", plan = "V153" }
    }
  }
  expect_failures = [var.nodes]
}

run "node_needs_plan_or_instance_id" {
  command = plan
  variables {
    nodes = {
      master-1 = { role = "server", plan = "V153" }
      worker-1 = { role = "agent" }
      lb-1     = { role = "lb", plan = "V153" }
    }
  }
  expect_failures = [var.nodes]
}

run "unknown_region_is_refused" {
  command = plan
  variables {
    region = "SYD"
  }
  expect_failures = [var.region]
}

run "unknown_term_is_refused" {
  command = plan
  variables {
    period = 3
  }
  expect_failures = [var.period]
}

run "public_key_is_checked" {
  command = plan
  variables {
    ssh_public_key = "-----BEGIN OPENSSH PRIVATE KEY-----"
  }
  expect_failures = [var.ssh_public_key]
}
