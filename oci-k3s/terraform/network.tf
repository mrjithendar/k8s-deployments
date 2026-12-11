# A VCN with one public subnet: the instances talk to the Contabo nodes over the internet, inside WireGuard. All of it
# is free (VCNs, internet gateways and security lists cost nothing; one public IPv4 per instance is free too).
locals {
  compartment_id = coalesce(var.compartment_ocid, var.tenancy_ocid)
}

resource "oci_core_vcn" "k3s" {
  compartment_id = local.compartment_id
  cidr_blocks    = [var.vcn_cidr]
  display_name   = "${var.cluster_name}-k3s"
  dns_label      = "k3s"
}

resource "oci_core_internet_gateway" "k3s" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.cluster_name}-k3s"
  enabled        = true
}

resource "oci_core_route_table" "k3s" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.cluster_name}-k3s"

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.k3s.id
  }
}

# The cloud's firewall. The instance has its own too (Oracle's Ubuntu image rejects everything but SSH with
# iptables): ../ansible/prepare-oci.yml opens it. Nothing serves web traffic here: Cloudflare sends visitors to the
# Contabo workers, and pods on these nodes are reached through the cluster.
resource "oci_core_security_list" "k3s" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.cluster_name}-k3s"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  dynamic "ingress_security_rules" {
    for_each = toset(var.ssh_cidrs)
    content {
      source   = ingress_security_rules.value
      protocol = "6" # TCP
      tcp_options {
        min = 22
        max = 22
      }
    }
  }

  dynamic "ingress_security_rules" {
    for_each = toset(var.wireguard_cidrs)
    content {
      source   = ingress_security_rules.value
      protocol = "17" # UDP
      udp_options {
        min = var.wireguard_port
        max = var.wireguard_port
      }
    }
  }

  # "Fragmentation needed": path MTU discovery, which the tunnel's large packets rely on.
  ingress_security_rules {
    source   = "0.0.0.0/0"
    protocol = "1" # ICMP
    icmp_options {
      type = 3
      code = 4
    }
  }
}

resource "oci_core_subnet" "k3s" {
  compartment_id             = local.compartment_id
  vcn_id                     = oci_core_vcn.k3s.id
  cidr_block                 = var.subnet_cidr
  display_name               = "${var.cluster_name}-k3s"
  dns_label                  = "nodes"
  route_table_id             = oci_core_route_table.k3s.id
  security_list_ids          = [oci_core_security_list.k3s.id]
  prohibit_public_ip_on_vnic = false
}
