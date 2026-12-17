# The cluster's nodes: the browser's requests leave from their public IPv4 addresses (k3s masquerades pod traffic),
# so the firewall lets only them reach Squid. Read from the cluster's own state, so a new node is let in on the next run.
data "terraform_remote_state" "cluster" {
  backend = "s3"
  config = {
    bucket = "jithendardharmapuri"
    key    = "terraform/contabo-k3s.tfstate"
    region = "us-east-1"
  }
}

locals {
  node_ips  = sort(distinct([for node in values(data.terraform_remote_state.cluster.outputs.nodes) : node.ipv4]))
  master_ip = one([for node in values(data.terraform_remote_state.cluster.outputs.nodes) : node.ipv4 if node.role == "server"])
  name      = "lab-us-proxy"
  # The proxy's clients: the cluster's nodes, and the linux-lab desktop (outside the cluster: not in its state).
  client_ips = sort(distinct(concat(local.node_ips, var.extra_client_ips)))
}

# Not every availability domain offers the micro shape: use the first that does.
data "oci_identity_availability_domains" "all" {
  compartment_id = var.tenancy_ocid
}

data "oci_core_shapes" "in_ad" {
  for_each            = toset(data.oci_identity_availability_domains.all.availability_domains[*].name)
  compartment_id      = var.tenancy_ocid
  availability_domain = each.key
}

locals {
  ads_with_shape = [for ad, shapes in data.oci_core_shapes.in_ad : ad if contains(shapes.shapes[*].name, var.shape)]
}

data "oci_core_images" "ubuntu" {
  compartment_id           = var.tenancy_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = var.shape
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

resource "oci_core_vcn" "proxy" {
  compartment_id = var.tenancy_ocid
  cidr_blocks    = ["10.77.0.0/24"]
  display_name   = local.name
}

resource "oci_core_internet_gateway" "proxy" {
  compartment_id = var.tenancy_ocid
  vcn_id         = oci_core_vcn.proxy.id
  display_name   = local.name
  enabled        = true
}

resource "oci_core_route_table" "proxy" {
  compartment_id = var.tenancy_ocid
  vcn_id         = oci_core_vcn.proxy.id
  display_name   = local.name

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.proxy.id
  }
}

# In: Squid's port from the cluster's nodes and the linux-lab desktop only, and the ICMP that path MTU discovery needs. No SSH: the VM is set up
# by cloud-init and replaced, never logged in to. Out: anything (websites, DNS, Ubuntu's updates).
resource "oci_core_security_list" "proxy" {
  compartment_id = var.tenancy_ocid
  vcn_id         = oci_core_vcn.proxy.id
  display_name   = local.name

  dynamic "ingress_security_rules" {
    for_each = local.client_ips
    content {
      protocol    = "6"
      source      = "${ingress_security_rules.value}/32"
      description = contains(local.node_ips, ingress_security_rules.value) ? "Squid from a cluster node" : "Squid from the linux-lab desktop"
      tcp_options {
        min = 3128
        max = 3128
      }
    }
  }

  # SSH from the control-plane node only, and only during the workflow's diagnose action (var.ssh_from_master).
  dynamic "ingress_security_rules" {
    for_each = var.ssh_from_master ? [local.master_ip] : []
    content {
      protocol    = "6"
      source      = "${ingress_security_rules.value}/32"
      description = "SSH from the control-plane node (diagnose)"
      tcp_options {
        min = 22
        max = 22
      }
    }
  }

  ingress_security_rules {
    protocol    = "1"
    source      = "0.0.0.0/0"
    description = "Path MTU discovery"
    icmp_options {
      type = 3
      code = 4
    }
  }

  egress_security_rules {
    protocol    = "all"
    destination = "0.0.0.0/0"
  }
}

resource "oci_core_subnet" "proxy" {
  compartment_id    = var.tenancy_ocid
  vcn_id            = oci_core_vcn.proxy.id
  cidr_block        = "10.77.0.0/24"
  display_name      = local.name
  route_table_id    = oci_core_route_table.proxy.id
  security_list_ids = [oci_core_security_list.proxy.id]
}

resource "random_password" "proxy" {
  length  = 32
  special = false
}

# Oracle cannot move a VM between hardware series (AMD E2 micro ↔ Arm A1): a change of shape replaces the VM, which
# also takes the new shape's Ubuntu image (aarch64 or x86_64). The replacement gets a new address; the workflow then
# writes the new Secret. replace_triggered_by fires only when terraform_data.shape CHANGES, not when it is first
# created: for a VM made before it existed, run the workflow once with replace_vm.
resource "terraform_data" "shape" {
  # The SSH key, Squid's settings and the first-boot script too: cloud-init uses them only at first boot, so a change
  # needs a new VM. The address stays (oci_core_public_ip.proxy).
  input = {
    shape          = var.shape
    ssh_public_key = var.ssh_public_key
    squid_conf     = filesha256("${path.module}/squid.conf")
    cloud_init     = filesha256("${path.module}/cloud-init.yaml.tftpl")
  }
}

resource "oci_core_instance" "proxy" {
  compartment_id      = var.tenancy_ocid
  availability_domain = local.ads_with_shape[0]
  shape               = var.shape
  display_name        = local.name

  dynamic "shape_config" {
    for_each = var.shape == "VM.Standard.A1.Flex" ? [1] : []
    content {
      ocpus         = var.ocpus
      memory_in_gbs = var.memory_gbs
    }
  }

  # No address of its own: the reserved one below moves to each new VM, so the cluster's Secret keeps one address.
  create_vnic_details {
    subnet_id        = oci_core_subnet.proxy.id
    assign_public_ip = false
    display_name     = local.name
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_gbs
  }

  # The VM reads this once, at first boot. The password is also in the state (encrypted S3) and in the cluster's
  # Secret; OCI keeps user_data in the instance's metadata, which Squid refuses to reach (169.254.0.0/16 is denied).
  metadata = merge(var.ssh_public_key == "" ? {} : { ssh_authorized_keys = var.ssh_public_key }, {
    user_data = base64encode(templatefile("${path.module}/cloud-init.yaml.tftpl", {
      proxy_user     = var.proxy_user
      proxy_password = random_password.proxy.result
      squid_conf     = file("${path.module}/squid.conf")
    }))
  })

  lifecycle {
    # A newer Ubuntu image must not replace the VM (and change its address): unattended-upgrades patches it in place.
    ignore_changes       = [source_details[0].source_id]
    replace_triggered_by = [terraform_data.shape]
    # The new VM first: when Oracle has no capacity for it ("Out of host capacity", common for A1), the apply fails
    # with the old VM and the cluster's Secret untouched, so the lab browser keeps its proxy. Both shapes are Always
    # Free, so the two VMs may overlap for the few minutes of a switch.
    create_before_destroy = true

    precondition {
      condition     = length(local.ads_with_shape) > 0
      error_message = "No availability domain of this region offers ${var.shape}."
    }
    precondition {
      condition     = length(data.oci_core_images.ubuntu.images) > 0
      error_message = "No Ubuntu 24.04 image for ${var.shape} in this region."
    }
    precondition {
      condition     = length(local.node_ips) > 0
      error_message = "The cluster's state names no node addresses: nothing could use the proxy."
    }
  }
}

# The proxy's fixed public address (KAN-114): reserved, so it outlives the VM. A replacement VM (new shape, new
# settings, or the workflow's repair) takes it over before the old VM goes (create_before_destroy above), and the
# cluster's Secret never changes address. Oracle does not let a Free Tier account incur charges: if reserved addresses
# were not free there, creating it would fail rather than bill.
data "oci_core_vnic_attachments" "proxy" {
  compartment_id = var.tenancy_ocid
  instance_id    = oci_core_instance.proxy.id
}

data "oci_core_private_ips" "proxy" {
  vnic_id = data.oci_core_vnic_attachments.proxy.vnic_attachments[0].vnic_id
}

resource "oci_core_public_ip" "proxy" {
  compartment_id = var.tenancy_ocid
  lifetime       = "RESERVED"
  display_name   = local.name
  private_ip_id  = one([for ip in data.oci_core_private_ips.proxy.private_ips : ip.id if ip.is_primary])
}
