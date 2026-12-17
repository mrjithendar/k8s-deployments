# The nodes are not listed here: every plan reads them from the Contabo account. A server is a node when it is in
# `region` below, is not cancelled, and has one of these plans, which gives its role:
#   add a node      buy a server with one of these plans in the control panel, at the same location as the others (one
#                   private network spans one data center), then run the workflow: it takes the server over and
#                   REINSTALLS it, and names it in the panel (jithendar-worker-4, say)
#   remove a node   give it a display name in the panel that does not start with "jithendar-"; the next apply drains
#                   it and cancels it. Do not cancel it in the panel yourself: Terraform cancels it after the drain.
#   keep a server out of the cluster  give it such a display name before the next run
# Product ids are in the table under "Create a new instance" at api.contabo.com.
plans = {
  V153 = "server" # Cloud VPS 4: the k3s control plane (exactly one)
  V166 = "agent"  # Cloud VPS 6 NVMe: the workers
}

# Kubernetes labels per node, set by k3s when the node first registers (see node_labels in _variables.tf). worker-4 is
# the Cloud VPS 6 that was linux-lab: the Ubuntu desktop chart runs there only (docs/contabo-worker-4.md).
node_labels = {
  worker-4 = { "moks.io/gui" = "true" }
}

# The k3s nodes' own traffic runs over a Contabo private network that Terraform creates and keeps every node in.
private_network = true

# How web traffic reaches the workers:
#   "dns"         Cloudflare round-robin DNS: one proxied record per worker for the hostname below. Free, no health
#                 checks. Records not made here (the Hetzner one today) stay in the rotation until deleted at Cloudflare.
#   "cloudflare"  Cloudflare Load Balancing with health checks (a paid add-on: one endpoint per worker).
#   "haproxy"     HAProxy on a server of its own: give its plan the role "lb" above (a plan no other node has).
load_balancer = "dns"

# Optional: point a hostname at the active load balancer (needs the secret CLOUDFLARE_API_TOKEN).
cloudflare = {
  account_id = "a5f17e1bb4331919a2c03c1798ab055b",
  zone_id    = "0823d2dc1683fa70f89429562e3e5dab",
  hostname   = "jithendar.com"
}

# Region of the nodes and of their private network: EU, US-central, US-east, US-west, SIN, UK, AUS, JPN or IND.
# Servers elsewhere are not nodes.
region = "EU"

# Ubuntu 24.04, Contabo's standard image "ubuntu-24.04" (listed by `cntb get images`). A server is reinstalled with it
# when it is taken over.
image_id = "d64d5c6c-9dda-4e38-8174-0ee282474d8a"

# The linux-lab worker (lab_worker.tf, decision D-405 in moks-cms): the personal desktop VPS, which joins k3s as a
# dedicated, tainted worker for Lab Jobs only. Terraform only finds it and, with private_network = true, keeps it in the
# k3s private network; it never takes it over or reinstalls it. Turning private_network on means Contabo adds the server
# to the network and it needs a restart for the card: its owner approves that first, in a pull request of its own.
lab_worker = {
  node_name       = "linux-lab"
  display_name    = "linux-lab"
  private_network = true
}
