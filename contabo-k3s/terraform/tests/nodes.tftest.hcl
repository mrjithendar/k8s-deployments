# terraform test, with mock providers: no Contabo access and nothing ordered.
mock_provider "contabo" {
  mock_resource "contabo_secret" {
    defaults = { id = "4242" }
  }
  mock_resource "contabo_instance" {
    defaults = {
      ip_config = [{
        v4 = [{ ip = "192.0.2.10", gateway = "192.0.2.1", netmask_cidr = 24 }]
        v6 = []
      }]
    }
  }
}

mock_provider "ansible" {}

variables {
  nodes = {
    master-1 = { role = "server", plan = "V153" }
    worker-1 = { role = "agent", plan = "V155" }
    worker-2 = { role = "agent", plan = "V155", instance_id = "201234567" }
  }
  region         = "IND"
  period         = 1
  image_id       = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
  ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA0000000000000000000000000000000000000000000"
}

run "servers_and_inventory" {
  command = apply

  assert {
    condition = (contabo_instance.node["master-1"].product_id == "V153"
    && contabo_instance.node["worker-1"].product_id == "V155")
    error_message = "Each node is ordered with its own plan."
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
    error_message = "instance_id takes over an existing server."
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
    condition     = output.worker_ips == ["192.0.2.10", "192.0.2.10"]
    error_message = "worker_ips lists the workers only."
  }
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

run "plan_must_be_a_product_id" {
  command = plan
  variables {
    nodes = {
      master-1 = { role = "server", plan = "Cloud VPS 4" }
    }
  }
  expect_failures = [var.nodes]
}

run "public_key_is_checked" {
  command = plan
  variables {
    ssh_public_key = "-----BEGIN OPENSSH PRIVATE KEY-----"
  }
  expect_failures = [var.ssh_public_key]
}
