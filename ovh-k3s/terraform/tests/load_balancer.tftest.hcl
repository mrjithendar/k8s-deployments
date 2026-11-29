# terraform test, with mock providers: no OVHcloud access and nothing ordered.
mock_provider "ovh" {
  mock_data "ovh_me" {
    defaults = { ovh_subsidiary = "IN" }
  }
  mock_data "ovh_vps" {
    defaults = { ips = ["192.0.2.10", "2001:db8::10"] }
  }
  mock_resource "ovh_iploadbalancing" {
    defaults = { service_name = "loadbalancer-test", ipv4 = "198.51.100.1" }
  }
  mock_resource "ovh_iploadbalancing_tcp_farm" {
    defaults = { id = "7" }
  }
}

mock_provider "ansible" {}

variables {
  datacenter = "SYD"
  nodes = {
    master-1 = { role = "server", plan = "vps-2027-model1" }
    worker-1 = { role = "agent", plan = "vps-2027-model3" }
    worker-2 = { role = "agent", plan = "vps-2027-model3" }
  }
  load_balancer = { plan = "iplb-lb1", zone = "syd" }
}

run "load_balancer_in_front_of_the_workers" {
  command = apply

  assert {
    condition     = ovh_iploadbalancing.edge["edge"].plan_option[0].plan_code == "iplb-zone-lb1-syd"
    error_message = "The order must carry the location option of the plan."
  }
  assert {
    condition = sort(keys(ovh_iploadbalancing_tcp_farm_server.worker)) == tolist(
      ["worker-1-http", "worker-1-https", "worker-2-http", "worker-2-https"]
    )
    error_message = "One farm server per worker and listener, none for the control plane."
  }
  assert {
    condition     = alltrue([for s in ovh_iploadbalancing_tcp_farm_server.worker : s.proxy_protocol_version == "v2"])
    error_message = "PROXY protocol v2 is on unless turned off."
  }
  assert {
    condition = (ovh_iploadbalancing_tcp_frontend.edge["http"].port == "80"
    && ovh_iploadbalancing_tcp_frontend.edge["https"].port == "443")
    error_message = "Frontends on 80 and 443."
  }
  assert {
    condition     = output.load_balancer_ip == "198.51.100.1"
    error_message = "The load balancer's address is an output."
  }
  assert {
    condition     = strcontains(ansible_host.node["worker-1"].variables.extra_agent_args, "enablelb=true")
    error_message = "Workers are labelled for ServiceLB."
  }
  assert {
    condition     = !strcontains(ansible_host.node["master-1"].variables.extra_server_args, "enablelb")
    error_message = "The control plane is not."
  }
}

run "proxy_protocol_off" {
  command = apply

  variables {
    load_balancer = { plan = "iplb-lb1", zone = "syd", proxy_protocol = false }
  }

  assert {
    condition     = alltrue([for s in ovh_iploadbalancing_tcp_farm_server.worker : s.proxy_protocol_version == null])
    error_message = "proxy_protocol = false sends no header."
  }
}

run "no_load_balancer" {
  command = plan

  variables {
    load_balancer = null
  }

  assert {
    condition = (length(ovh_iploadbalancing.edge) == 0 && length(ovh_iploadbalancing_tcp_farm.edge) == 0
      && length(ovh_iploadbalancing_tcp_farm_server.worker) == 0 && length(ovh_iploadbalancing_tcp_frontend.edge) == 0
    && length(ovh_iploadbalancing_refresh.edge) == 0)
    error_message = "Without var.load_balancer nothing is ordered."
  }
}

run "unknown_plan_is_refused" {
  command = plan

  variables {
    load_balancer = { plan = "iplb-dedicated", zone = "SYD" }
  }

  expect_failures = [var.load_balancer]
}
