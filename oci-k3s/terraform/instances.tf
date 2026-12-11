data "oci_identity_availability_domains" "all" {
  compartment_id = var.tenancy_ocid
}

# Newest Canonical Ubuntu 24.04 for Arm (not the Minimal variant), as the Contabo nodes run 24.04.
data "oci_core_images" "ubuntu" {
  compartment_id           = local.compartment_id
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = "VM.Standard.A1.Flex"
  state                    = "AVAILABLE"
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"

  filter {
    name   = "display_name"
    values = ["^Canonical-Ubuntu-24\\.04-aarch64-.*"]
    regex  = true
  }
}

resource "oci_core_instance" "node" {
  for_each = var.instances

  compartment_id      = local.compartment_id
  availability_domain = data.oci_identity_availability_domains.all.availability_domains[each.value.availability_domain - 1].name
  display_name        = "${var.cluster_name}-${each.key}"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = each.value.ocpus
    memory_in_gbs = each.value.memory_gb
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.k3s.id
    assign_public_ip = true
    hostname_label   = each.key
    display_name     = "${var.cluster_name}-${each.key}"
  }

  source_details {
    source_type             = "image"
    source_id               = coalesce(var.image_id, try(data.oci_core_images.ubuntu.images[0].id, null))
    boot_volume_size_in_gbs = each.value.boot_volume_gb
  }

  metadata = {
    ssh_authorized_keys = var.ssh_public_key
  }

  # Terminating the instance deletes its boot volume, so a removed node does not keep using the 200 GB allowance.
  preserve_boot_volume = false

  lifecycle {
    # A newer Ubuntu image or another SSH key would replace (wipe) the instance: they apply to new instances only.
    ignore_changes = [source_details[0].source_id, metadata]

    precondition {
      condition     = var.image_id != null || length(data.oci_core_images.ubuntu.images) > 0
      error_message = "No Canonical Ubuntu 24.04 aarch64 image in this region: set image_id."
    }
  }
}

# The data volume (var.instances[*].data_volume_gb): PostgreSQL lives here. Paravirtualized, at the consistent device
# path /dev/oracleoci/oraclevdb, which ../ansible/prepare-oci.yml formats (only when empty) and mounts.
resource "oci_core_volume" "data" {
  for_each = { for name, node in var.instances : name => node if node.data_volume_gb > 0 }

  compartment_id      = local.compartment_id
  availability_domain = oci_core_instance.node[each.key].availability_domain
  display_name        = "${var.cluster_name}-${each.key}-data"
  size_in_gbs         = each.value.data_volume_gb

  lifecycle {
    # PostgreSQL's data. To really delete it, remove this line first.
    prevent_destroy = true
  }
}

resource "oci_core_volume_attachment" "data" {
  for_each = oci_core_volume.data

  attachment_type = "paravirtualized"
  instance_id     = oci_core_instance.node[each.key].id
  volume_id       = each.value.id
  device          = "/dev/oracleoci/oraclevdb"
  display_name    = "${var.cluster_name}-${each.key}-data"
}
