# The OCI k3s workers. Always Free: 2 OCPUs and 12 GB of A1 in total (one instance, or two that share them), 200 GB of
# boot volumes, in the home region only. Oracle may reclaim an Always Free instance that stays idle (under 20% CPU,
# network and memory for 7 days); k3s and its pods keep it busy.
#   add a node     add an entry oci-N with its own wireguard_host, inside the totals above, and run ../apply.sh
#   remove a node  drain it and uninstall k3s from it first (../README.md), then delete its entry and run ../apply.sh
instances = {
  oci-1 = {
    ocpus          = 2
    memory_gb      = 12
    boot_volume_gb = 80
    # PostgreSQL's disk (vars/contabo-k3s.tfvars in ../../minikube-infrastructure pins it to this node). 80 + 100 leaves
    # 20 GB of the 200 GB allowance.
    data_volume_gb = 100
    wireguard_host = 1
    # Only pods that tolerate this run here (PostgreSQL does, through var.postgres_placement): the node is far from the
    # Contabo ones, and Oracle may stop it. DaemonSets without the toleration stay off it too.
    taints = ["node.jithendar.com/dedicated=postgres:NoSchedule"]
  }
}

# Your tenancy's home region (Console: Profile → Tenancy → Home region). Instances elsewhere are billed.
region = "CHANGE-ME"
