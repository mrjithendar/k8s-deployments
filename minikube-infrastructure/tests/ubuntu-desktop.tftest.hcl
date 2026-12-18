# The Ubuntu desktop on the GUI node (ubuntu-desktop.tf). Mock providers only: no cluster is contacted.
# Run: terraform init -backend=false && terraform test -filter=tests/ubuntu-desktop.tftest.hcl
mock_provider "helm" {}
mock_provider "kubernetes" {
  override_data {
    target = data.kubernetes_secret_v1.gateway_basic_auth
    values = {
      data = {
        "prometheus-remote-write" = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "prometheus"              = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-push"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-read"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "redis"                   = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "docling"                 = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
      }
    }
  }
  # Two nodes with a public address (k3s --node-external-ip), one twice over, and an IPv6 one that is left out.
  override_data {
    target = data.kubernetes_nodes.ubuntu_desktop
    values = {
      nodes = [
        { status = [{ addresses = [{ type = "InternalIP", address = "10.0.0.14" }, { type = "ExternalIP", address = "203.0.113.9" }] }] },
        { status = [{ addresses = [{ type = "InternalIP", address = "10.0.0.11" }, { type = "ExternalIP", address = "203.0.113.4" }, { type = "ExternalIP", address = "2001:db8::4" }] }] },
        { status = [{ addresses = [{ type = "ExternalIP", address = "203.0.113.9" }] }] },
      ]
    }
  }
}
mock_provider "random" {}
mock_provider "time" {}

# The numbers below are test values, not a recommendation: the owner chooses the real ones (vars/contabo-k3s.tfvars).
variables {
  postgres_allowed_ips               = ["192.0.2.1/32"]
  redis_allowed_ips                  = ["192.0.2.1/32"]
  github_runners_config_url          = "https://github.com/mrjithendar"
  github_runners_app_id              = "1"
  github_runners_app_installation_id = "2"
  github_runners_app_private_key     = "-----BEGIN RSA PRIVATE KEY-----"
  ubuntu_desktop_rdp_allowed_cidrs   = ["192.0.2.10", "198.51.100.0/24"]
  ubuntu_desktop_image_digest        = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
}

run "ubuntu_desktop_off_by_default" {
  command = plan

  assert {
    condition     = length(helm_release.ubuntu_desktop) == 0 && length(kubernetes_namespace_v1.ubuntu_desktop) == 0
    error_message = "Without var.ubuntu_desktop there is no desktop."
  }
}

run "ubuntu_desktop_with_the_owners_numbers" {
  command = plan
  variables {
    ubuntu_desktop = {
      cpu_request    = "1"
      memory_request = "1Gi"
      cpu_limit      = "2"
      memory_limit   = "2Gi"
      priority       = 100
      node           = "worker-4"
    }
  }

  assert {
    condition     = helm_release.ubuntu_desktop[0].namespace == "ubuntu-desktop" && helm_release.ubuntu_desktop[0].wait == false
    error_message = "Release ubuntu-desktop is in namespace ubuntu-desktop and does not wait for the pod (it needs the password Secret first)."
  }

  assert {
    condition = (
      kubernetes_namespace_v1.ubuntu_desktop[0].metadata[0].labels["pod-security.kubernetes.io/enforce"] == "baseline" &&
      kubernetes_namespace_v1.ubuntu_desktop[0].metadata[0].labels["istio-injection"] == "disabled"
    )
    error_message = "Namespace ubuntu-desktop enforces Pod Security baseline and stays out of the mesh."
  }

  assert {
    condition = yamldecode(helm_release.ubuntu_desktop[0].values[1]) == {
      resources = {
        requests = { cpu = "1", memory = "1Gi" }
        limits   = { cpu = "2", memory = "2Gi" }
      }
      priorityClass = { value = 100 }
      shmSize       = null
      node          = "worker-4"
    }
    error_message = "The chart gets the owner's numbers and the node."
  }

  assert {
    condition     = nonsensitive(yamldecode(helm_release.ubuntu_desktop[0].values[2])) == { rdp = { allowedCidrs = ["192.0.2.10/32", "198.51.100.0/24"], disabled = false } }
    error_message = "The allow-list is its own values document, with bare addresses as /32."
  }

  assert {
    condition     = issensitive(helm_release.ubuntu_desktop[0].values[2]) && !issensitive(helm_release.ubuntu_desktop[0].values[1])
    error_message = "Only the allow-list is hidden in plans; the owner's numbers stay readable."
  }

  assert {
    condition     = yamldecode(helm_release.ubuntu_desktop[0].values[3]) == { egress = { nodeAddresses = ["203.0.113.4/32", "203.0.113.9/32"] } }
    error_message = "The desktop gets every node's public IPv4 address once, as a /32, to deny it outbound."
  }

  assert {
    condition     = can(yamldecode(helm_release.ubuntu_desktop[0].values[0]).chartChecksum)
    error_message = "A template edit re-plans the release (chart_checksum)."
  }
}

run "ubuntu_desktop_waits_for_its_image" {
  command = plan
  variables {
    ubuntu_desktop = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
    # "none", not "": coalesce skips an empty string and would take the digest that values.yaml now carries.
    ubuntu_desktop_image_digest = "none"
  }
  assert {
    condition     = length(helm_release.ubuntu_desktop) == 0 && length(kubernetes_namespace_v1.ubuntu_desktop) == 1
    error_message = "Without an image digest the release must wait (the chart refuses to render) while the namespace exists for the password."
  }
}

run "ubuntu_desktop_without_an_allowlist" {
  command = plan
  variables {
    ubuntu_desktop_rdp_allowed_cidrs = []
    ubuntu_desktop                   = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }

  assert {
    condition     = nonsensitive(yamldecode(helm_release.ubuntu_desktop[0].values[2])).rdp.allowedCidrs == []
    error_message = "No allow-list: nobody reaches RDP directly."
  }
}

# "rdp": "disabled" in contabo-k3s/ip-allow-list.json: no list, and the chart keeps a policy that denies everyone.
run "ubuntu_desktop_rdp_disabled" {
  command = plan
  variables {
    ubuntu_desktop_rdp_allowed_cidrs = []
    ubuntu_desktop_rdp_disabled      = true
    ubuntu_desktop                   = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }

  assert {
    condition     = nonsensitive(yamldecode(helm_release.ubuntu_desktop[0].values[2])).rdp == { allowedCidrs = [], disabled = true }
    error_message = "The explicit off switch reaches the chart as rdp.disabled with an empty list."
  }
}

run "ubuntu_desktop_rdp_disabled_refuses_a_list" {
  command = plan
  variables {
    ubuntu_desktop_rdp_disabled = true
    ubuntu_desktop              = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }
  expect_failures = [helm_release.ubuntu_desktop]
}

run "ubuntu_desktop_refuses_a_network_with_host_bits" {
  command = plan
  variables {
    ubuntu_desktop_rdp_allowed_cidrs = ["198.51.100.7/24"]
    ubuntu_desktop                   = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }
  expect_failures = [helm_release.ubuntu_desktop]
}

run "ubuntu_desktop_refuses_a_network_wider_than_16" {
  command = plan
  variables {
    ubuntu_desktop_rdp_allowed_cidrs = ["10.0.0.0/8"]
    ubuntu_desktop                   = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }
  expect_failures = [helm_release.ubuntu_desktop]
}

run "ubuntu_desktop_refuses_a_bad_quantity" {
  command = plan
  variables {
    ubuntu_desktop = { cpu_request = "1", memory_request = "1GB", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "worker-4" }
  }
  expect_failures = [var.ubuntu_desktop]
}

run "ubuntu_desktop_refuses_a_system_priority" {
  command = plan
  variables {
    ubuntu_desktop = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 2000000000, node = "worker-4" }
  }
  expect_failures = [var.ubuntu_desktop]
}

run "ubuntu_desktop_refuses_a_missing_node" {
  command = plan
  variables {
    ubuntu_desktop = { cpu_request = "1", memory_request = "1Gi", cpu_limit = "2", memory_limit = "2Gi", priority = 100, node = "" }
  }
  expect_failures = [var.ubuntu_desktop]
}

run "the_owners_numbers_in_contabo_k3s_tfvars" {
  command = plan
  variables {
    ubuntu_desktop = {
      cpu_request    = "500m"
      memory_request = "1Gi"
      cpu_limit      = "2000m"
      memory_limit   = "4Gi"
      priority       = 0
      shm_size       = "512Mi"
      node           = "worker-4"
    }
  }

  assert {
    condition     = yamldecode(helm_release.ubuntu_desktop[0].values[1]).shmSize == "512Mi" && yamldecode(helm_release.ubuntu_desktop[0].values[1]).priorityClass.value == 0
    error_message = "The values in vars/contabo-k3s.tfvars pass every check."
  }
}
