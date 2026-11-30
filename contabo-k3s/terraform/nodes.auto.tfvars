# The only file to edit to grow or shrink the cluster. Then: ../reconcile.sh, or the Create Contabo k3s workflow.
# plan is a Contabo product id (the table under "Create a new instance" at api.contabo.com):
#   V153  Cloud VPS 4: 4 vCPU,  8 GB RAM, 100 GB SSD
#   V155  Cloud VPS 8: 8 vCPU, 24 GB RAM, 300 GB SSD
# Every node is bought in the Contabo control panel, at the same location as the others (one private network spans
# one data center), and named here as the panel shows it; the workflow looks up the instance ids. Terraform takes
# them over and REINSTALLS them.
# master-1: buy a Cloud VPS 4 next to the workers, put its name in place of TODO, then run the workflow with
# replace = master-1 and allow_cancel ticked: the master ordered earlier in India is cancelled, and this one, a new
# control plane, takes its place (the workers are reset and join it).
nodes = {
  master-1 = { role = "server", instance_id = "vmi3800934" }
  worker-1 = { role = "agent", instance_id = "vmi3800877" }
  worker-2 = { role = "agent", instance_id = "vmi3800876" }
  worker-3 = { role = "agent", instance_id = "vmi3800875" }
}

# The k3s nodes' own traffic runs over a Contabo private network that Terraform creates and keeps every node in.
private_network = true

# How web traffic reaches the workers:
#   "dns"         Cloudflare round-robin DNS: one proxied record per worker for the hostname below. Free, no health
#                 checks. Records not made here (the Hetzner one today) stay in the rotation until deleted at Cloudflare.
#   "cloudflare"  Cloudflare Load Balancing with health checks (a paid add-on: one endpoint per worker).
#   "haproxy"     add  lb-1 = { role = "lb", plan = "V153" }  to nodes.
load_balancer = "dns"

# Optional: point a hostname at the active load balancer (needs the secret CLOUDFLARE_API_TOKEN).
cloudflare = {
  account_id = "a5f17e1bb4331919a2c03c1798ab055b",
  zone_id    = "0823d2dc1683fa70f89429562e3e5dab",
  hostname   = "jithendar.com"
}

# Region of the private network and of servers ordered through the API: EU, US-central, US-east, US-west, SIN, UK, AUS,
# JPN or IND. The nodes were bought in the panel in EU.
region = "EU"

# Contract term of servers ordered through the API, in months: 1, 12 or 24. Longer terms cost less a month, but a
# removed server is cancelled only at the end of its term and billed until then.
period = 1

# Ubuntu 24.04, Contabo's standard image "ubuntu-24.04" (listed by `cntb get images`).
image_id = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
