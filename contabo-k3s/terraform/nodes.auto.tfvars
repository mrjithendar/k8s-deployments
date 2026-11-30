# The only file to edit to grow or shrink the cluster. Then: ../reconcile.sh, or the Create Contabo k3s workflow.
# plan is a Contabo product id (the table under "Create a new instance" at api.contabo.com):
#   V153  Cloud VPS 4: 4 vCPU,  8 GB RAM, 100 GB SSD
#   V155  Cloud VPS 8: 8 vCPU, 24 GB RAM, 300 GB SSD
nodes = {
  master-1 = { role = "server", plan = "V153" }
  worker-1 = { role = "agent", plan = "V155" }
  worker-2 = { role = "agent", plan = "V155" }
  worker-3 = { role = "agent", plan = "V155" }
}

# Region of every node: EU, US-central, US-east, US-west, SIN, UK, AUS, JPN or IND (India).
region = "IND"

# Contract term of new servers, in months: 1, 12 or 24. Longer terms cost less a month, but a removed server is
# cancelled only at the end of its term and billed until then.
period = 1

# Ubuntu 24.04, Contabo's standard image "ubuntu-24.04" (listed by `cntb get images`).
image_id = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
