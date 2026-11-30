# k3s on Contabo VPS

One small control-plane node, any number of workers and an optional HAProxy load balancer on Contabo VPS, driven by
one variables file. Terraform orders the servers (or takes over ones bought in the control panel), points the web
apps' hostname at the load balancer, and records the servers as the Ansible inventory; Ansible installs the firewall,
k3s and HAProxy. There is no hosts file.

> **Status: not applied yet.** No server has been ordered, and nothing here has run against Contabo's API. Run a
> plan and read it before the first apply.

## Add or remove a node

Edit [`terraform/nodes.auto.tfvars`](terraform/nodes.auto.tfvars):

```hcl
nodes = {
  master-1 = { role = "server", plan = "V153" }          # Cloud VPS 4, ordered through the API
  worker-1 = { role = "agent", instance_id = "vmi1234567" } # Cloud VPS 8 with 150 GB NVMe, bought in the panel
  worker-2 = { role = "agent", instance_id = "vmi1234568" }
  worker-3 = { role = "agent", instance_id = "vmi1234569" }
  lb-1     = { role = "lb", plan = "V153" }              # HAProxy
}
load_balancer = "dns"
region        = "EU"
period        = 1
```

A node has `plan` (Terraform orders it) or `instance_id` (Terraform takes over a server bought in the control panel
and **reinstalls** it). The workers use `instance_id` because Contabo's API cannot order Cloud VPS 8 with 150 GB NVMe:
buy them in the control panel in the same region, then put each server's name as the panel shows it (`vmiNNNNNNN`)
or its instance id in place of `TODO`. Until then every plan stops on the `TODO`, so nothing is ordered by mistake.
The workflow and `reconcile.sh` look names up with `instance-ids.sh --resolve` before Terraform runs (Terraform needs
the instance id, a different number); `./instance-ids.sh vmi1234567 ...` prints them too.

Then deploy: [from GitHub](#from-github) (after merging), or from your machine:

```bash
./reconcile.sh --plan   # what would be ordered or cancelled; changes nothing
./reconcile.sh          # do it (Terraform asks before applying; --yes skips the question)
```

The key is the Kubernetes node name. `reconcile.sh` runs, in order:

1. **Drain** (`ansible/drain-removed.yml`): workers in the cluster that are no longer in the file are drained,
   k3s is uninstalled from them, and they are deleted from the cluster. Control-plane nodes are never drained.
   It reaches the servers on the addresses Contabo reports now (a refresh-only plan), not the ones the last apply
   stored, so a server that moved data center or was reinstalled with a new address is still found.
2. **`terraform apply`**: orders a server for each new entry and cancels the server of each removed one, keeps the
   k3s nodes in the private network, and points the hostname at the load balancer.
3. **Private network cards** (`ansible/private-network.yml`): a node in the network without its card yet is
   restarted through Contabo (`restart-instance.sh`), one at a time; a card without its address gets it by netplan.
4. **Firewall** (`ansible/prepare.yml`): SSH by key only, and ufw on every node with the node-to-node ports open to
   the current nodes' public and private addresses only. Rules of removed nodes and old administrator ranges are
   deleted.
5. **k3s control plane**, then **agents of a previous control plane** (`ansible/k3s-rejoin.yml`): when the master was
   replaced, the cluster is new; a worker whose copy of the server CA differs has k3s uninstalled so that it joins
   afresh.
6. **k3s** (`k3s.orchestration.site` from [k3s-ansible](https://github.com/k3s-io/k3s-ansible)): idempotent, so
   existing nodes are left alone and new ones join.
7. **HAProxy** (`ansible/load-balancer.yml`) on the node with role `lb`, if there is one.
8. **Check** (`ansible/verify.yml`): every node in the file is Ready, and HAProxy runs.

## Load balancer

Contabo has no load balancer product, so the choice is one line in `nodes.auto.tfvars`:

| `load_balancer` | What carries the traffic | Needs |
|---|---|---|
| `"dns"` (set now) | Cloudflare round-robin DNS: one proxied A record per worker. Cloudflare picks one per request and retries another when a worker does not answer; no health checks. Free. Records for the hostname not made here (such as another cluster's) stay in the rotation until deleted at Cloudflare. | `cloudflare` set and `CLOUDFLARE_API_TOKEN` with Zone → DNS → Edit. |
| `"haproxy"` | The `lb` server runs HAProxy: TCP 80 and 443 to the workers, a worker leaving after 3 failed checks 5 s apart. | A node with role `lb` (one Cloud VPS 4). |
| `"cloudflare"` | A Cloudflare load balancer over the workers' 80/443, with TCP health checks every 60 s from the Cloudflare region nearest the servers (the base plan checks from one region; buy one endpoint per worker). | `cloudflare` set, Cloudflare's paid Load Balancing add-on, and `CLOUDFLARE_API_TOKEN`. |
| `"none"` | Nothing: point DNS at `terraform output worker_ips` yourself. | |

To switch, change the line and apply. The `lb` server can stay while Cloudflare is active: HAProxy keeps running on
it, ready to switch back. With `cloudflare` set, Terraform points the hostname at the active one: a proxied record for
the HAProxy server, or the Cloudflare load balancer.

```hcl
cloudflare = { account_id = "<account id>", zone_id = "<zone id>", hostname = "apps.example.com" }
```

- **Cloudflare stays in front either way,** so HAProxy sends no PROXY protocol header (the Cloudflare load balancer
  cannot) and the gateway reads the visitor's address from `CF-Connecting-IP`. `lb_send_proxy` in
  `ansible/group_vars/lb.yml` turns the header on for a gateway that requires it, behind HAProxy only.
- **The token** needs DNS edit on the zone; for `"cloudflare"` also Load Balancers edit on the zone and Load
  Balancing: Monitors and Pools edit on the account.
- **Who may reach HAProxy:** `lb_allowed_cidrs` in `ansible/group_vars/lb.yml` (everyone by default; Cloudflare's
  ranges are enough when it proxies the hostname).
- **Nothing serves yet:** until a gateway listens on the workers' 80/443, every health check fails.

## How Contabo differs

- **Removing a server cancels it.** Contabo keeps it running, and billed, until its contract ends. That is why the
  drain step uninstalls k3s from it: otherwise its agent would register the node again.
- **Contract term.** `period` is 1, 12 or 24 months for new servers. Longer terms cost less a month and are paid
  for to the end, even after the server is removed from the file.
- **Plans and regions cannot change in place.** Editing a node's `plan` or the `region` changes nothing on existing
  servers (Terraform warns about a plan; it cannot see a region). To resize or move a server ordered here, edit the
  file, then run the workflow with the node's name in `replace` and `allow_cancel` ticked: the old server is
  cancelled and a new one ordered. Servers bought in the panel cannot be rebuilt this way; buy them in the right
  region and plan. Keep every node in one region: the nodes talk over public addresses.
- **No reinstalls by accident.** Changing the image, SSH key or login would reinstall (wipe) every server, so
  Terraform applies them to new servers only. A new SSH key reaches existing servers only if you install it.
- **Servers bought in the control panel** can be taken over: add `instance_id = "<id>"` to the node's entry. The
  server is reinstalled with the image and key here.

## From GitHub

[`create-contabo-k3s.yml`](../.github/workflows/create-contabo-k3s.yml) (**Actions → Create Contabo k3s**) runs
only when started by hand on `master`. `plan` changes nothing; `apply` orders paid servers. Nothing has to run on your
own machine: edit `terraform/nodes.auto.tfvars` (on github.com is fine), keep the secrets below set, and start the
workflow. Two boxes guard `apply`, and one field rebuilds servers:

- `allow_cancel`: without it, a plan that cancels a server stops.
- `allow_dns_takeover`: without it, a plan that points a hostname which already has DNS records elsewhere (A, AAAA or
  CNAME not made here, such as a live site) at this cluster stops. The plan's summary names the hostname.
- `replace`: node names, comma separated (e.g. `master-1`). Each server is cancelled and ordered again with the
  file's current region and plan; it needs `allow_cancel`. Servers taken over by `instance_id` are refused.

When the plan changes anything at Cloudflare, it first checks that `CLOUDFLARE_API_TOKEN` may read the zone's DNS
records, its load balancers and the account's monitors, and names any permission the token lacks, before anything is
ordered.

This repository is public, so the run logs hide addresses, server names and ids: take them from the Contabo control
panel.

### Once: environment and secrets

```bash
R=mrjithendar/k8s-deployments
# Environment contabo-k3s, usable from master only.
gh api -X PUT repos/$R/environments/contabo-k3s \
  -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true'
gh api -X POST repos/$R/environments/contabo-k3s/deployment-branch-policies -f name=master
```

| Secret of environment `contabo-k3s` | Value |
|---|---|
| `CONTABO_CLIENT_ID`, `CONTABO_CLIENT_SECRET` | Contabo Customer Control Panel → Account → Security (API). |
| `CONTABO_API_USER`, `CONTABO_API_PASSWORD` | Same page: the API user (your login email) and the API password you set there. |
| `K3S_TOKEN` | Any long random string. Keep a copy, and never change it once the cluster exists. |
| `SSH_PRIVATE_KEY` | A private key **without a passphrase**. New servers get its public half; Ansible logs in with it. |
| `ADMIN_CIDRS` | Optional but advised: your address, e.g. `203.0.113.4/32` (comma separated). Unset, the Kubernetes API is open to the internet. |
| `CLOUDFLARE_API_TOKEN` | Only with `cloudflare` set: see [Load balancer](#load-balancer) for its permissions. |

Set one with `gh secret set NAME --env contabo-k3s -R $R` (it asks for the value), or in **Settings → Environments
→ contabo-k3s**. The AWS role for the state is the existing variable `MK4_TERRAFORM_ROLE_ARN`; the workflow limits
its session to this cluster's state object.

### kubectl access

The workflow keeps no kubeconfig (a public repository's artifacts can be downloaded). Copy it from the server, into
its own file:

```bash
(umask 077; ssh -i ~/.ssh/<key> root@<server-address> cat /etc/rancher/k3s/k3s.yaml \
  | sed 's/127.0.0.1/<server-address>/; s/: default$/: contabo-k3s/' > ~/.kube/contabo-k3s.yaml)
KUBECONFIG=~/.kube/contabo-k3s.yaml kubectl get nodes
```

## Running from your own machine

| Need | How |
|---|---|
| Tools | `terraform` (1.10+), `ansible-playbook` (2.16+) with Python `netaddr`, `jq`. The collections in `ansible/requirements.yml` are installed by `reconcile.sh`. |
| Contabo API | `CNTB_OAUTH2_CLIENT_ID`, `CNTB_OAUTH2_CLIENT_SECRET`, `CNTB_OAUTH2_USER`, `CNTB_OAUTH2_PASS` in the environment (the four values above). |
| State | AWS credentials for the S3 bucket in `terraform/_versions.tf` (key `terraform/contabo-k3s.tfstate`). |
| Join secret | `export K3S_TOKEN=...`, the same value as the workflow's secret. |
| SSH | The key loaded (`ssh-add ~/.ssh/<key>`) and `export TF_VAR_ssh_public_key="$(ssh-keygen -y -f ~/.ssh/<key>)"`. |
| Access | `export ADMIN_CIDRS=203.0.113.4/32`, the same value as the secret: each run sets the API rules to what it was given. |
| Cloudflare | `export CLOUDFLARE_API_TOKEN=...`, only with `cloudflare` set. |

This run also adds a `k3s-ansible` context to your kubeconfig and makes it current.

## What to know

- **Plans.** `plan` is a Contabo product id; the table is under "Create a new instance" at
  [api.contabo.com](https://api.contabo.com/). V153 is Cloud VPS 4 (4 vCPU, 8 GB RAM, 100 GB SSD); V155 is Cloud
  VPS 8 (8 vCPU, 24 GB RAM, 300 GB SSD). The NVMe variants are the Cloud VPS Plus plans (V159 to V164).
- **Image.** `image_id` is Contabo's standard Ubuntu 24.04 image (`ubuntu-24.04` in `cntb get images`).
- **Network.** With `private_network = true`, Terraform creates a Contabo private network (`<cluster_name>-k3s`) and
  keeps every k3s node in it. k3s then uses the private addresses (`--node-ip`; the agents join the server there, and
  flannel's WireGuard tunnels run between them), keeping the public ones for ServiceLB (`--node-external-ip`). A
  network lies in one data center, so buy every node at the same location; a server elsewhere stops the apply with
  that message. Without it, the nodes use their public addresses, still inside WireGuard. ufw limits the node ports
  to the nodes either way; k3s-ansible's own firewall rules are off (`manage_firewall: false`): they open those ports
  to everyone.
- **SSH** is open to the internet, keys only, because GitHub's runners have no fixed address. Ansible logs in as
  `root` (`ssh_user`).
- **ServiceLB.** k3s's ServiceLB publishes the edge on ports 80 and 443 of every worker (only workers carry its node
  label); the load balancer sends traffic there. Traefik is disabled: this repository installs its own edge. This
  repository's gateway expects a PROXY protocol header, so it needs its own settings here (see Load balancer).
- **One control-plane node.** If it is down, running workloads keep serving but nothing is rescheduled. Back up
  `/var/lib/rancher/k3s/server` on it. The variables refuse zero or several servers.
- **Removing a worker** needs the cluster to have room for its pods; the drain waits five minutes per node and the
  run stops if it cannot finish, before anything is cancelled.

## Layout

| Path | Contents |
|---|---|
| `terraform/nodes.auto.tfvars` | The node list, load balancer choice, region, contract term and image. The only file to edit day to day. |
| `terraform/nodes.tf` | One `contabo_instance` per node, the SSH key secret, and the plan/region drift check. |
| `terraform/cloudflare.tf` | The hostname's DNS records (round robin or HAProxy) or Cloudflare load balancer, monitor and pool. |
| `terraform/private_network.tf` | The Contabo private network of the k3s nodes, and their private addresses. |
| `terraform/inventory.tf` | `ansible_host` / `ansible_group` resources: the inventory, with each node's k3s arguments. |
| `terraform/tests/` | `terraform test` with mock providers. |
| `ansible/terraform_provider.yml` | Dynamic inventory that reads those resources from the Terraform state. |
| `ansible/prepare.yml`, `ansible/drain-removed.yml`, `ansible/verify.yml` | SSH and firewall on every server; drain and k3s removal of removed workers; check that the nodes are Ready and HAProxy runs. |
| `ansible/private-network.yml`, `ansible/k3s-rejoin.yml` | Private network cards and addresses; resetting workers of a replaced control plane. |
| `ansible/load-balancer.yml`, `ansible/templates/haproxy.cfg.j2` | HAProxy on the `lb` server. |
| `ansible/group_vars/` | `k3s_cluster.yml`: k3s version, join secret, `ADMIN_CIDRS` (from the environment). `lb.yml`: who may reach HAProxy, PROXY protocol. `all.yml`: `ssh_cidrs`. |
| `reconcile.sh` | The eight steps above. `--help` lists what it needs. |
| `instance-ids.sh`, `restart-instance.sh`, `contabo-api.sh`, `test-instance-ids.sh` | Instance ids of servers bought in the control panel, by name (`--resolve` rewrites the names in a tfvars file); restarting a server through Contabo; their shared API calls; their test against a fake API. |
| `test-playbooks.sh` | Pull-request test of the playbooks, firewall rules and HAProxy, on a throwaway runner. |
