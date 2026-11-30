# The only file to edit to grow or shrink the cluster. Then: ../reconcile.sh, or the Create Contabo k3s workflow.
# plan is a Contabo product id (the table under "Create a new instance" at api.contabo.com):
#   V153  Cloud VPS 4: 4 vCPU,  8 GB RAM, 100 GB SSD
#   V155  Cloud VPS 8: 8 vCPU, 24 GB RAM, 300 GB SSD
# The workers are NVMe servers the API cannot order: bought in the Contabo control panel (in the region below) and
# named here as the panel shows them; the workflow looks up their instance ids. Terraform takes them over and
# REINSTALLS them.
nodes = {
  master-1 = { role = "server", plan = "V153" }
  worker-1 = { role = "agent", instance_id = "vmi3800877" }
  worker-2 = { role = "agent", instance_id = "vmi3800876" }
  worker-3 = { role = "agent", instance_id = "vmi3800875" }
}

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

# Region of the servers ordered through the API (master-1): EU, US-central, US-east, US-west, SIN, UK, AUS, JPN or IND.
# The workers were bought in the panel in EU, and every node should be in the same region. A server cannot move: to
# change one's region, run the workflow with its name in "replace" (it is cancelled and ordered again here).
region = "EU"

# Contract term of servers ordered through the API, in months: 1, 12 or 24. Longer terms cost less a month, but a
# removed server is cancelled only at the end of its term and billed until then.
period = 1

# Ubuntu 24.04, Contabo's standard image "ubuntu-24.04" (listed by `cntb get images`).
image_id = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
