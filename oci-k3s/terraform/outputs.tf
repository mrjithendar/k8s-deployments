output "nodes" {
  description = "The OCI k3s workers: node name => public and WireGuard addresses."
  value = { for name, instance in oci_core_instance.node : name => {
    public_ip    = instance.public_ip
    wireguard_ip = local.wireguard_ip[name]
    data_volume  = try(oci_core_volume.data[name].id, null)
  } }
}
