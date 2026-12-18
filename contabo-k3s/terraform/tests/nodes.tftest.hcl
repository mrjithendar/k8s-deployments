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

# The servers ../discover-nodes.sh would find. Each is instance 101, the id every mocked contabo_instance gets.
mock_provider "external" {
  mock_data "external" {
    defaults = {
      result = {
        master-1 = "{\"instance_id\":\"101\",\"role\":\"server\"}"
        worker-1 = "{\"instance_id\":\"101\",\"role\":\"agent\"}"
        worker-2 = "{\"instance_id\":\"101\",\"role\":\"agent\"}"
        lb-1     = "{\"instance_id\":\"101\",\"role\":\"lb\"}"
      }
    }
  }
}

# Every variable is set here: terraform test also reads nodes.auto.tfvars, whose real values must not change the tests.
variables {
  plans           = { V153 = "server", V166 = "agent", V155 = "lb" }
  node_labels     = {}
  load_balancer   = "haproxy"
  cloudflare      = null
  private_network = false
  region          = "IND"
  image_id        = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
  ssh_public_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA0000000000000000000000000000000000000000000"
}

run "servers_and_inventory" {
  command = apply

  assert {
    condition = (data.external.servers.query.region == "IND" && data.external.servers.query.cluster == "jithendar"
    && jsondecode(data.external.servers.query.plans) == { V153 = "server", V166 = "agent", V155 = "lb" })
    error_message = "discover-nodes.sh is asked for the servers of the region, with each plan's role."
  }
  assert {
    condition = (sort(keys(contabo_instance.node)) == tolist(["lb-1", "master-1", "worker-1", "worker-2"])
    && alltrue([for i in contabo_instance.node : i.existing_instance_id == "101"]))
    error_message = "Every server found is taken over by its instance id."
  }
  assert {
    condition = alltrue([for name, i in contabo_instance.node : i.display_name == "jithendar-${name}"
    && i.region == "IND" && i.default_user == "root" && i.image_id == "d64d5c6c-9dda-4e38-8174-0ee282474d8a"])
    error_message = "Each server gets its node name as display name (the name sticks to it), the login and the image."
  }
  assert {
    condition     = alltrue([for i in contabo_instance.node : i.ssh_keys == tolist([4242])])
    error_message = "Every server gets the SSH key secret."
  }
  assert {
    condition = (output.k3s_nodes == tolist(["master-1", "worker-1", "worker-2"])
    && output.k3s_workers == tolist(["worker-1", "worker-2"]))
    error_message = "k3s_nodes lists every node but HAProxy's; k3s_workers the workers."
  }
  assert {
    condition = (ansible_host.node["worker-1"].variables.ansible_host == "192.0.2.10"
    && ansible_host.node["worker-1"].variables.ansible_user == "root")
    error_message = "The inventory has each server's public IPv4 and login."
  }
  assert {
    condition = (alltrue([for c in ["traefik", "servicelb", "local-storage"] :
      strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--disable=${c}")])
      && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--disable=metrics-server")
    && !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-label"))
    error_message = "k3s leaves the edge and local-path storage to minikube-infrastructure and keeps its metrics-server; workers get no ServiceLB label."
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
  assert {
    condition     = length(cloudflare_dns_record.rdp) == 0
    error_message = "Without cloudflare.rdp_hostname there is no RDP record."
  }
}

run "rdp_record_for_the_gui_worker" {
  command = apply
  variables {
    cloudflare  = { account_id = "acc", zone_id = "zone", hostname = "apps.example.com", rdp_hostname = "rdp.example.com" }
    node_labels = { worker-2 = { "moks.io/gui" = "true" }, master-1 = { "moks.io/gui" = "true" } }
  }

  assert {
    condition = (keys(cloudflare_dns_record.rdp) == ["worker-2"]
      && cloudflare_dns_record.rdp["worker-2"].name == "rdp.example.com"
      && cloudflare_dns_record.rdp["worker-2"].type == "A"
      && cloudflare_dns_record.rdp["worker-2"].content == "192.0.2.10"
    && !cloudflare_dns_record.rdp["worker-2"].proxied)
    error_message = "rdp_hostname: one DNS-only A record per GUI worker, from the server's own address (a GUI label on a server is not a worker)."
  }
  assert {
    condition     = keys(cloudflare_dns_record.web) == ["lb-1"] && cloudflare_dns_record.web["lb-1"].proxied
    error_message = "The web hostname's record is unchanged by the RDP record."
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
      && strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--kube-proxy-arg=nodeport-addresses=primary")
      && strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--kube-proxy-arg=nodeport-addresses=primary")
      && strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--tls-san=10.0.0.11")
      && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--flannel-external-ip")
    && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--flannel-backend"))
    error_message = "k3s runs on the private address, pod traffic over flannel's default VXLAN there (no WireGuard), NodePorts open on the private address only, and keeps the public one as the external address."
  }
  assert {
    condition = (ansible_host.node["worker-1"].variables.private_ip == "10.0.0.11"
      && ansible_host.node["worker-1"].variables.private_prefix == "22"
      && ansible_host.node["worker-1"].variables.private_network_status == "ok"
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
      && strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--flannel-backend=wireguard-native --flannel-external-ip")
      && !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-ip")
    && !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "nodeport-addresses"))
    error_message = "Without private_network: no network, and k3s keeps the public addresses, with pod traffic inside WireGuard."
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
  override_data {
    target = data.external.servers
    values = {
      result = {
        master-1 = "{\"instance_id\":\"101\",\"role\":\"server\"}"
        worker-1 = "{\"instance_id\":\"101\",\"role\":\"agent\"}"
      }
    }
  }
  expect_failures = [data.external.servers]
}

run "cloudflare_needs_its_settings" {
  command = plan
  variables {
    load_balancer = "cloudflare"
  }
  expect_failures = [var.load_balancer]
}

run "exactly_one_control_plane" {
  command = plan
  override_data {
    target = data.external.servers
    values = {
      result = {
        master-1 = "{\"instance_id\":\"101\",\"role\":\"server\"}"
        master-2 = "{\"instance_id\":\"102\",\"role\":\"server\"}"
        lb-1     = "{\"instance_id\":\"101\",\"role\":\"lb\"}"
      }
    }
  }
  expect_failures = [data.external.servers]
}

run "no_control_plane_is_refused" {
  command = plan
  override_data {
    target = data.external.servers
    values = {
      result = {
        worker-1 = "{\"instance_id\":\"101\",\"role\":\"agent\"}"
        lb-1     = "{\"instance_id\":\"101\",\"role\":\"lb\"}"
      }
    }
  }
  expect_failures = [data.external.servers]
}

# The earlier runs applied worker-1 as server 101. Now another server carries that name: the plan stops.
run "a_name_keeps_its_server" {
  command = plan
  override_data {
    target = data.external.servers
    values = {
      result = {
        master-1 = "{\"instance_id\":\"101\",\"role\":\"server\"}"
        worker-1 = "{\"instance_id\":\"102\",\"role\":\"agent\"}"
        worker-2 = "{\"instance_id\":\"101\",\"role\":\"agent\"}"
        lb-1     = "{\"instance_id\":\"101\",\"role\":\"lb\"}"
      }
    }
  }
  expect_failures = [contabo_instance.node]
}

run "plans_are_checked" {
  command = plan
  variables {
    plans = { V153 = "master", cloud-vps-6 = "agent" }
  }
  expect_failures = [var.plans]
}

run "unknown_region_is_refused" {
  command = plan
  variables {
    region = "SYD"
  }
  expect_failures = [var.region]
}

# worker-4's moks.io/gui label (nodes.auto.tfvars) reaches k3s through the agent's arguments, on that node only.
run "node_labels_reach_only_their_node" {
  command = apply

  variables {
    node_labels = { worker-2 = { "moks.io/gui" = "true" } }
  }

  assert {
    condition = (strcontains(ansible_host.node["worker-2"].variables.extra_agent_args, "--node-label=moks.io/gui=true")
      && !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "--node-label")
    && !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--node-label"))
    error_message = "A node's labels go to that node's k3s arguments only."
  }
}

# Labels for a node that is not (yet) in the account only warn: the plan that takes the server over must run.
run "node_labels_for_a_missing_node_warn" {
  command = plan

  variables {
    node_labels = { worker-9 = { "moks.io/gui" = "true" } }
  }

  expect_failures = [check.node_labels_name_k3s_nodes]
}

run "node_labels_must_be_valid_kubernetes_labels" {
  command = plan

  variables {
    node_labels = { worker-1 = { "moks.io/gui" = "yes please" } }
  }

  expect_failures = [var.node_labels]
}

run "public_key_is_checked" {
  command = plan
  variables {
    ssh_public_key = "-----BEGIN OPENSSH PRIVATE KEY-----"
  }
  expect_failures = [var.ssh_public_key]
}

run "no_extra_service_account_issuer_by_default" {
  command = apply

  assert {
    condition     = !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "service-account-issuer")
    error_message = "With no extra issuer, k3s keeps its own issuer and gets no service-account-issuer argument."
  }
}

run "extra_service_account_issuer_signs_first_and_keeps_k3s_own" {
  command = apply
  variables {
    service_account_issuers = ["https://moks-lab-oidc-111111111111.s3.eu-central-1.amazonaws.com"]
  }

  assert {
    condition     = strcontains(ansible_host.node["master-1"].variables.extra_server_args, "--kube-apiserver-arg=service-account-issuer=https://moks-lab-oidc-111111111111.s3.eu-central-1.amazonaws.com --kube-apiserver-arg=service-account-issuer=https://kubernetes.default.svc.cluster.local")
    error_message = "The extra issuer comes first (it signs new tokens) and k3s's own issuer stays after it."
  }
  assert {
    condition     = !strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "service-account-issuer")
    error_message = "Only the server gets the issuer arguments."
  }
}

run "rejects_a_non_https_issuer" {
  command = plan
  variables {
    service_account_issuers = ["http://example.com"]
  }
  expect_failures = [var.service_account_issuers]
}
