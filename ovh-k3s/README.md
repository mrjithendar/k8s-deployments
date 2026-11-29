# k3s on OVHcloud VPS

One small control-plane node and any number of workers on OVHcloud VPS, driven by one variables file. Terraform
orders the servers and records them as the Ansible inventory; Ansible installs the firewall and k3s. There is no
hosts file.

> **Status: not applied yet.** Written on 2026-11-29 without a Terraform binary or an OVHcloud account at hand, so
> `terraform validate` first ran in this pull request's check (`.github/workflows/check-ovh-k3s.yml`) and nothing
> has been ordered. Run `./reconcile.sh --plan` and read the plan before the first apply.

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

Then:

```bash
./reconcile.sh --plan   # what would be ordered or terminated; changes nothing
./reconcile.sh          # do it (Terraform asks before applying; --yes skips the question)
```

The key is the Kubernetes node name. `reconcile.sh` runs, in order:

1. **Drain** (`ansible/drain-removed.yml`): workers in the cluster that are no longer in the file are drained and
   deleted while their server still exists. Control-plane nodes are never drained.
2. **`terraform apply`**: orders a VPS for each new entry and terminates the VPS of each removed one.
3. **Firewall** (`ansible/prepare.yml`): ufw on every node, with the node-to-node ports open to the current node
   list only.
4. **k3s** (`k3s.orchestration.site` from [k3s-ansible](https://github.com/k3s-io/k3s-ansible)): idempotent, so
   existing nodes are left alone and new ones join.

## Before the first run

| Need | How |
|---|---|
| Tools | `terraform` (1.10+), `ansible-playbook`, `jq`. The collections in `ansible/requirements.yml` are installed by `reconcile.sh`. |
| OVHcloud API | `OVH_ENDPOINT`, `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY` in the environment. The consumer key needs `/vps/*`, `/me` and the order routes. |
| State | AWS credentials for the S3 bucket in `terraform/_versions.tf` (key `terraform/ovh-k3s.tfstate`). |
| Join secret | `export K3S_TOKEN=...` (any long random string; keep it, every later run needs the same one). |
| Sizes and place | Real plan codes and `datacenter` in `nodes.auto.tfvars`. The plan code is the `planCode` in the VPS configurator's address. |
| SSH | Either set `ssh_public_key` **and** `image_id` (the provider takes the key only with an image id), or use the login OVHcloud emails for each new VPS and install your key before step 3. |
| Access | `admin_cidrs` in `ansible/group_vars/k3s_cluster.yml`: your own address instead of `0.0.0.0/0`. |

This repository is public: nothing above goes in a file here.

## What to know

- **Billing.** Applying orders servers on the account's default payment method. `duration = "P1M"` is monthly with
  no commitment. A 12-month term (`P12M`) is paid upfront and is not refunded when the node is removed from the
  file, so keep it for nodes that stay.
- **Network.** OVHcloud VPS have no private network. Nodes use their public addresses; pod traffic runs inside
  flannel's WireGuard tunnels (`--flannel-backend=wireguard-native`), and ufw limits the node ports to the nodes.
- **Load balancing.** k3s's ServiceLB publishes the edge on ports 80 and 443 of every worker.
  `terraform output worker_ips` lists the addresses to put behind proxied Cloudflare records. Traefik is disabled:
  this repository installs its own edge.
- **One control-plane node.** If it is down, running workloads keep serving but nothing is rescheduled. Back up
  `/var/lib/rancher/k3s/server` on it. The variables refuse zero or several servers.
- **Removing a worker** needs the cluster to have room for its pods; the drain waits five minutes per node and the
  run stops if it cannot finish, before anything is terminated.

## Layout

| Path | Contents |
|---|---|
| `terraform/nodes.auto.tfvars` | The node list and the datacenter. The only file to edit day to day. |
| `terraform/nodes.tf` | One `ovh_vps` per node and its public IPv4. |
| `terraform/inventory.tf` | `ansible_host` / `ansible_group` resources: the inventory, with each node's k3s arguments. |
| `ansible/terraform_provider.yml` | Dynamic inventory that reads those resources from the Terraform state. |
| `ansible/prepare.yml`, `ansible/drain-removed.yml` | Firewall; drain of removed workers. |
| `ansible/group_vars/k3s_cluster.yml` | k3s version, join secret (from the environment), `admin_cidrs`. |
| `reconcile.sh` | The four steps above. `--help` lists what it needs. |
