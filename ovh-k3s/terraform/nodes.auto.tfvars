# The only file to edit to grow or shrink the cluster. Then: ../reconcile.sh
# Loaded automatically (*.auto.tfvars). Plan codes are placeholders until the sizes are chosen: the code is the
# planCode in the configurator's address (ovhcloud.com/en-in/vps/configurator/?planCode=vps-2027-model4).

# 6 vCPU, 12 GB, 100 GB	₹1,374 worker 
# 2 vCPU, 4 GB, 40 GB	₹504 master
nodes = {
  master-1 = { role = "server", plan = "vps-2027-model1" }
  worker-1 = { role = "agent", plan = "vps-2027-model3" }
  worker-2 = { role = "agent", plan = "vps-2027-model3" }
  worker-3 = { role = "agent", plan = "vps-2027-model3" }
}

# One datacenter for every node. Sydney is the Asia/Oceania location the configurator offered for this range.
datacenter = "SYD"

# OVHcloud Load Balancer in front of the workers: Pack 1 in Sydney, ₹1,707 a month before GST (India price list,
# 2026-11-29), plus traffic beyond what it includes. Remove the line for none.
load_balancer = { plan = "iplb-lb1", zone = "syd" }
