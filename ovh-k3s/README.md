# k3s on OVHcloud VPS

One small control-plane node and any number of workers on OVHcloud VPS, driven by one variables file. Terraform
orders the servers and records them as the Ansible inventory; Ansible installs the firewall and k3s. There is no
hosts file.

> **Status: not applied yet.** No server has been ordered. Run a plan and read it before the first apply.

## Add or remove a node

Edit [`terraform/nodes.auto.tfvars`](terraform/nodes.auto.tfvars):

```hcl
nodes = {
  master-1 = { role = "server", plan = "vps-2027-model1" }
  worker-1 = { role = "agent", plan = "vps-2027-model3" }
  worker-2 = { role = "agent", plan = "vps-2027-model3" }
  worker-3 = { role = "agent", plan = "vps-2027-model3" }
}
```

Then deploy: [from GitHub](#from-github) (after merging), or from your machine:

```bash
./reconcile.sh --plan   # what would be ordered or terminated; changes nothing
./reconcile.sh          # do it (Terraform asks before applying; --yes skips the question)
```

The key is the Kubernetes node name. `reconcile.sh` runs, in order:

1. **Drain** (`ansible/drain-removed.yml`): workers in the cluster that are no longer in the file are drained and
   deleted while their server still exists. Control-plane nodes are never drained.
2. **`terraform apply`**: orders a VPS for each new entry and terminates the VPS of each removed one; the load
   balancer's backends follow the list.
3. **Firewall** (`ansible/prepare.yml`): SSH by key only, and ufw on every node with the node-to-node ports open to
   the current node list only. Rules of removed nodes and old administrator ranges are deleted.
4. **k3s** (`k3s.orchestration.site` from [k3s-ansible](https://github.com/k3s-io/k3s-ansible)): idempotent, so
   existing nodes are left alone and new ones join.
5. **Check** (`ansible/verify.yml`): every node in the file is Ready.

## Load balancer

`load_balancer` in `nodes.auto.tfvars` orders an [OVHcloud Load Balancer](https://www.ovhcloud.com/en/network/load-balancer/)
in front of the workers; remove the line and none is ordered.

```hcl
load_balancer = { plan = "iplb-lb1", zone = "syd" }
```

- **Billing:** monthly, per location (Pack 1 in Sydney: ₹1,707 before GST on 2026-11-29), plus traffic beyond what
  it includes.
- **What it does:** one public address (`terraform output load_balancer_ip`, for the DNS records), TCP on 80 and 443
  to every worker, a TCP health check every 30 s. TLS stays on the gateway.
- **PROXY protocol v2** is sent to the workers, so the gateway sees the visitor's address. The gateway must expect it
  (this repository's does); one that does not needs `proxy_protocol = false` in the line above.
- **Down until a gateway exists:** a new cluster has nothing listening on 80/443, so every backend fails its check.
- **Lock the gateway to the load balancer.** The workers' 80/443 stay reachable directly (expect ServiceLB to bypass
  ufw), where anyone could send their own PROXY header and pose as any address. On the gateway's Service, set
  `loadBalancerSourceRanges` to `terraform output load_balancer_source_ips`, each with `/32`; ServiceLB enforces it.
- **Not tried against OVHcloud yet.** The configuration is tested with mock providers only.

## From GitHub

[`create-ovh-k3s.yml`](../.github/workflows/create-ovh-k3s.yml) (**Actions → Create OVH k3s**) runs only when
started by hand on `master`. `plan` changes nothing; `apply` orders paid servers and the load balancer. It refuses
to terminate either unless `allow_terminate` is ticked. This repository is public, so the run logs hide addresses and
ids: take them from the OVHcloud control panel.

### Once: environment and secrets

```bash
R=mrjithendar/k8s-deployments
# Environment ovh-k3s, usable from master only.
gh api -X PUT repos/$R/environments/ovh-k3s \
  -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true'
gh api -X POST repos/$R/environments/ovh-k3s/deployment-branch-policies -f name=master
```

| Secret of environment `ovh-k3s` | Value |
|---|---|
| `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY` | An OVHcloud API token (India account: `https://ca.api.ovh.com/createToken/`) with GET, POST, PUT and DELETE on `/vps`, `/vps/*`, `/ipLoadbalancing`, `/ipLoadbalancing/*`, `/me`, `/me/*` and `/order/*`. |
| `K3S_TOKEN` | Any long random string. Keep a copy, and never change it once the cluster exists. |
| `OVH_SSH_PRIVATE_KEY` | A private key **without a passphrase**; its public half goes on every server. |
| `OVH_ADMIN_CIDRS` | Optional but advised: your address, e.g. `203.0.113.4/32` (comma separated). Unset, the Kubernetes API is open to the internet. |

Set one with `gh secret set NAME --env ovh-k3s -R $R` (it asks for the value), or in **Settings → Environments →
ovh-k3s**. Optional variable `OVH_ENDPOINT` (default `ovh-ca`). The AWS role for the state is the existing variable
`MK4_TERRAFORM_ROLE_ARN`; the workflow limits its session to this cluster's state object.

### The first apply, and every new server

OVHcloud emails a login for each new VPS and does not have your key, so the run stops at **Firewall**. For each new
server:

```bash
ssh ubuntu@<address>                                  # the emailed password; change it if asked, then exit
ssh-copy-id -i ~/.ssh/ovh_k3s.pub ubuntu@<address>    # the public half of OVH_SSH_PRIVATE_KEY
```

Run `apply` again: nothing is ordered twice, and it continues with the firewall and k3s.

### kubectl access

The workflow keeps no kubeconfig (a public repository's artifacts can be downloaded). Copy it from the server, into
its own file:

```bash
(umask 077; ssh -i ~/.ssh/ovh_k3s ubuntu@<server-address> sudo cat /etc/rancher/k3s/k3s.yaml \
  | sed 's/127.0.0.1/<server-address>/; s/: default$/: ovh-k3s/' > ~/.kube/ovh-k3s.yaml)
KUBECONFIG=~/.kube/ovh-k3s.yaml kubectl get nodes
```

## Running from your own machine

| Need | How |
|---|---|
| Tools | `terraform` (1.10+), `ansible-playbook` (2.16+) with Python `netaddr`, `jq`. The collections in `ansible/requirements.yml` are installed by `reconcile.sh`. |
| OVHcloud API | `OVH_ENDPOINT`, `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY` in the environment. The consumer key needs `/vps`, `/vps/*`, `/ipLoadbalancing`, `/ipLoadbalancing/*`, `/me`, `/me/*` and `/order/*`. |
| State | AWS credentials for the S3 bucket in `terraform/_versions.tf` (key `terraform/ovh-k3s.tfstate`). |
| Join secret | `export K3S_TOKEN=...`, the same value as the workflow's secret. |
| SSH | The key above loaded (`ssh-add ~/.ssh/ovh_k3s`). |
| Access | `export ADMIN_CIDRS=203.0.113.4/32`, the same value as `OVH_ADMIN_CIDRS`: each run sets the API rules to what it was given. |

This run also adds a `k3s-ansible` context to your kubeconfig and makes it current.

## What to know

- **Sizes and place.** Plan codes and `datacenter` are in `nodes.auto.tfvars`; the plan code is the `planCode` in the
  VPS configurator's address.
- **Billing.** Applying orders servers on the account's default payment method. `duration = "P1M"` is monthly with
  no commitment. A 12-month term (`P12M`) is paid upfront and is not refunded when the node is removed from the
  file, so keep it for nodes that stay.
- **Resizing.** Changing a node's plan or the datacenter *replaces* the server, without draining it. Remove the node,
  apply, add it back, apply.
- **Network.** OVHcloud VPS have no private network. Nodes use their public addresses; pod traffic runs inside
  flannel's WireGuard tunnels (`--flannel-backend=wireguard-native`), and ufw limits the node ports to the nodes.
  k3s-ansible's own firewall rules are off (`manage_firewall: false`): they open those ports to everyone.
- **SSH** is open to the internet, keys only, because GitHub's runners have no fixed address.
- **ServiceLB.** k3s's ServiceLB publishes the edge on ports 80 and 443 of every worker (only workers carry its
  node label). The load balancer above sends traffic there; without one, put `terraform output worker_ips` behind
  proxied Cloudflare records. Traefik is disabled: this repository installs its own edge.
- **One control-plane node.** If it is down, running workloads keep serving but nothing is rescheduled. Back up
  `/var/lib/rancher/k3s/server` on it. The variables refuse zero or several servers.
- **Removing a worker** needs the cluster to have room for its pods; the drain waits five minutes per node and the
  run stops if it cannot finish, before anything is terminated.

## Layout

| Path | Contents |
|---|---|
| `terraform/nodes.auto.tfvars` | The node list, the datacenter and the load balancer. The only file to edit day to day. |
| `terraform/nodes.tf` | One `ovh_vps` per node and its public IPv4. |
| `terraform/load_balancer.tf`, `terraform/tests/` | The OVHcloud Load Balancer, its farms and backends; `terraform test` for them. |
| `terraform/inventory.tf` | `ansible_host` / `ansible_group` resources: the inventory, with each node's k3s arguments. |
| `ansible/terraform_provider.yml` | Dynamic inventory that reads those resources from the Terraform state. |
| `ansible/prepare.yml`, `ansible/drain-removed.yml`, `ansible/verify.yml` | SSH and firewall; drain of removed workers; check that the nodes are Ready. |
| `ansible/group_vars/k3s_cluster.yml` | k3s version, join secret and `ADMIN_CIDRS` (from the environment), `ssh_cidrs`. |
| `reconcile.sh` | The five steps above. `--help` lists what it needs. |
| `test-playbooks.sh` | Pull-request test of the playbooks and firewall rules, on a throwaway runner. |
