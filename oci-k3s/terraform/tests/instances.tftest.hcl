# terraform test, with mock providers: no OCI account, and nothing created.
mock_provider "oci" {
  mock_data "oci_identity_availability_domains" {
    defaults = {
      availability_domains = [{ name = "Abcd:AP-TEST-1-AD-1" }, { name = "Abcd:AP-TEST-1-AD-2" }]
    }
  }
  mock_data "oci_core_images" {
    defaults = { images = [{ id = "ocid1.image.oc1..test" }] }
  }
  mock_resource "oci_core_instance" {
    defaults = { public_ip = "198.51.100.7", availability_domain = "Abcd:AP-TEST-1-AD-1" }
  }
  mock_resource "oci_core_volume_attachment" {
    defaults = { device = "/dev/oracleoci/oraclevdb" }
  }
}

mock_provider "ansible" {}

variables {
  region         = "ap-test-1"
  tenancy_ocid   = "ocid1.tenancy.oc1..test"
  ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample test"
}

run "repository_tfvars" {
  command = plan

  assert {
    condition     = oci_core_instance.node["oci-1"].shape == "VM.Standard.A1.Flex"
    error_message = "The node is not an Always Free Arm shape."
  }
  assert {
    condition     = oci_core_volume.data["oci-1"].size_in_gbs + oci_core_instance.node["oci-1"].source_details[0].boot_volume_size_in_gbs <= 200
    error_message = "Boot and data volumes exceed 200 GB."
  }
}

run "no_data_volume" {
  command = plan
  variables {
    instances = { oci-1 = { ocpus = 2, memory_gb = 12, boot_volume_gb = 100, wireguard_host = 1 } }
  }

  assert {
    condition     = length(oci_core_volume.data) == 0
    error_message = "A data volume without data_volume_gb."
  }
}

run "over_the_free_tier" {
  command = plan
  variables {
    instances = {
      oci-1 = { ocpus = 2, memory_gb = 8, boot_volume_gb = 50, wireguard_host = 1 }
      oci-2 = { ocpus = 1, memory_gb = 4, boot_volume_gb = 50, wireguard_host = 2 }
    }
  }
  expect_failures = [var.instances]
}

run "too_much_storage" {
  command = plan
  variables {
    instances = { oci-1 = { ocpus = 2, memory_gb = 12, boot_volume_gb = 100, data_volume_gb = 150, wireguard_host = 1 } }
  }
  expect_failures = [var.instances]
}

run "home_region_not_set" {
  command = plan
  variables {
    region = "CHANGE-ME"
  }
  expect_failures = [var.region]
}

# Last: it applies (to the mocks), and the data volume refuses to be destroyed by a later run.
run "inventory" {
  command = apply

  assert {
    condition     = ansible_host.node["oci-1"].groups == tolist(["agent", "oci"])
    error_message = "The OCI node is not a worker of the cluster."
  }
  assert {
    condition     = ansible_host.node["oci-1"].variables.wireguard_ip == "10.200.0.1"
    error_message = "Wrong WireGuard address."
  }
  assert {
    condition     = ansible_host.node["oci-1"].variables.data_device == "/dev/oracleoci/oraclevdb"
    error_message = "The data volume's device is not passed to Ansible."
  }
  assert {
    condition = alltrue([for arg in [
      "--node-name=oci-1",
      "--node-ip=10.200.0.1",
      "--node-external-ip=198.51.100.7",
      "--node-label=node.jithendar.com/provider=oci",
      "--node-label=topology.kubernetes.io/region=ap-test-1",
      "--node-taint=node.jithendar.com/dedicated=postgres:NoSchedule",
    ] : strcontains(ansible_host.node["oci-1"].variables.extra_agent_args, arg)])
    error_message = "Missing k3s arguments: ${ansible_host.node["oci-1"].variables.extra_agent_args}"
  }
}
