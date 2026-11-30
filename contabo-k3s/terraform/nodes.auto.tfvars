# The only file to edit to grow or shrink the cluster. Then: ../reconcile.sh, or the Create Contabo k3s workflow.
# plan is a Contabo product id (the table under "Create a new instance" at api.contabo.com):
#   V153  Cloud VPS 4: 4 vCPU,  8 GB RAM, 100 GB SSD
#   V155  Cloud VPS 8: 8 vCPU, 24 GB RAM, 300 GB SSD
# The workers are Cloud VPS 8 with 150 GB NVMe, which the API cannot order: buy them in the Contabo control panel (same
# region as below), and replace each TODO with the server's instance id. Terraform takes them over and REINSTALLS them.
nodes = {
  master-1 = { role = "server", plan = "V153" }
  worker-1 = { role = "agent", instance_id = "vmi3800877" }
  worker-2 = { role = "agent", instance_id = "vmi3800876" }
  worker-3 = { role = "agent", instance_id = "vmi3800875" }
  lb-1     = { role = "lb", plan = "V153" } # HAProxy; remove when load_balancer is not "haproxy" and no standby is wanted
}

# Which load balancer serves the web apps: "haproxy" (lb-1), "cloudflare" (needs cloudflare below) or "none".
# Switch by changing this line and applying; lb-1 can stay as a standby while "cloudflare" is active.
load_balancer = "cloudflare"

# Optional: point a hostname at the active load balancer (needs the secret CLOUDFLARE_API_TOKEN).
cloudflare = {
  account_id = "a5f17e1bb4331919a2c03c1798ab055b",
  zone_id    = "0823d2dc1683fa70f89429562e3e5dab",
  hostname   = "jithendar.com"
}

# Region of every node: EU, US-central, US-east, US-west, SIN, UK, AUS, JPN or IND (India).
region = "IND"

# Contract term of servers ordered through the API, in months: 1, 12 or 24. Longer terms cost less a month, but a
# removed server is cancelled only at the end of its term and billed until then.
period = 1

# Ubuntu 24.04, Contabo's standard image "ubuntu-24.04" (listed by `cntb get images`).
image_id = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"
