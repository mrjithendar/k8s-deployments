# linux-lab as the dedicated Lab worker

linux-lab, the personal GNOME desktop VPS, joins the k3s cluster as one dedicated, tainted worker that runs only Lab
Jobs (Phase 17.1, Jira KAN-190 and KAN-204, moks-cms decision D-405). It replaces the MOKS Lab runner
([`linux-lab-runner.md`](linux-lab-runner.md), now retired). The desktop stays what it is: its account, xrdp, SSH,
Guacamole, Cloudflare Tunnel and the desktop's own firewall rules are not changed, and every changing action checks at
the end that `ssh.service` and `xrdp.service` still run.

| Part | Path |
| --- | --- |
| Workflow | [`.github/workflows/linux-lab-worker.yml`](../.github/workflows/linux-lab-worker.yml), "Contabo K3s - Linux Lab Worker Management" |
| Playbook | [`contabo-k3s/ansible/linux-lab-worker.yml`](../contabo-k3s/ansible/linux-lab-worker.yml) |
| Settings | [`contabo-k3s/ansible/vars/linux-lab-worker.yml`](../contabo-k3s/ansible/vars/linux-lab-worker.yml) |
| Terraform | [`contabo-k3s/terraform/lab_worker.tf`](../contabo-k3s/terraform/lab_worker.tf), `lab_worker` in `nodes.auto.tfvars` |
| Discovery | [`contabo-k3s/discover-lab-worker.sh`](../contabo-k3s/discover-lab-worker.sh) |

## What makes it a Lab worker

- Node name `linux-lab`, registered with its private network address only (`--node-ip`, no external IP).
- Labels `moks.io/workload=lab`, `moks.io/gui=true`, `moks.io/platform=linux`.
- Taint `moks.io/dedicated=lab:NoSchedule`: only pods that tolerate it (Lab Jobs) run there. DaemonSets that tolerate
  every taint still do; `preflight` lists them.
- Reservations for the desktop in `/etc/rancher/k3s/config.yaml.d/50-moks-lab-worker.yaml`: `system-reserved`
  (3.5 CPUs, 8 GiB), `kube-reserved` and `eviction-hard`. These are provisional; Phase 18 (KAN-191) measures them.
- The k3s agent at the server's own k3s version, from the same `k3s.orchestration` collection as the other nodes,
  with the collection's firewall management off. When ufw is active, the join adds rules (comment `moks-lab-worker`)
  that let in the cluster's private addresses and the pod and service networks, and nothing else.

## How the cluster keeps its hands off linux-lab

- **Terraform never takes it over.** `discover-nodes.sh` skips any server whose display name is not empty, its vmi
  name, or `<cluster>-…`, and linux-lab is shown as `linux-lab`. `lab_worker.tf` only reads it
  (`discover-lab-worker.sh`) and fails the plan unless exactly one server is called `linux-lab`, it is not cancelled,
  and it is not one of the managed nodes. Terraform never reinstalls or renames it.
- **Private network.** `lab_worker.private_network` (now `false`) puts linux-lab in the k3s private network through
  Terraform, so a later apply does not remove it. Turning it on is a pull request the owner approves, then a cluster
  apply, then the `network` action.
- **A cluster apply never drains or deletes it.** `drain-removed.yml` skips nodes labelled `moks.io/workload=lab`
  and the lab worker's node name.
- **Mode.** `linux_lab_mode` in `contabo-k3s/ansible/inventory/linux-lab.yml` is `dedicated-worker` (owner's approval,
  2026-12-17). `network`, `join`,
  `configure` and `upgrade` need `dedicated-worker`; `remove` needs it back at `standalone`. Each change is a pull
  request the owner approves. In `dedicated-worker` mode the desktop playbook's preflight accepts the k3s agent it
  otherwise stops on.

## Actions

Run "Contabo K3s - Linux Lab Worker Management" from master. It shares the cluster's queue (`terraform-contabo-k3s`),
reads Terraform's state only, and filters addresses and ids out of its public log. Every `kubectl` command names
`linux-lab`; no other node is changed, and no play runs on the cluster's workers.

| Action | Confirm | Mode | What |
| --- | --- | --- | --- |
| `preflight` | | any | Read only. OS, CPUs, memory, disk, the private network card and address, the API over the private network, CIDR clashes, the desktop's services, sessions in use, ufw, Docker. Blockers stop a join. |
| `plan` | | any | Read only. `preflight` plus what `join` would do (addresses masked). |
| `status` | | any | Read only. The node as the cluster sees it. |
| `verify` | | any | Read only. Fails unless the node is Ready with its labels and taint. |
| `restart` | `restart linux-lab` | any | Restarts linux-lab once through the Contabo API, then reports whether the private network card appeared and the desktop's services came back. Changes nothing else. Ends RDP and SSH sessions, so pick a quiet time. |
| `network` | `network linux-lab` | dedicated-worker | Brings up the private network card. If the card is missing, linux-lab is restarted through the Contabo API: this ends RDP and SSH sessions, so pick a quiet time. |
| `join` | `join linux-lab` | dedicated-worker | Installs and joins the k3s agent. Does nothing if the node is already Ready. |
| `configure` | | dedicated-worker | Puts the labels and taint back if they drifted. |
| `cordon` / `uncordon` | | any | Stops or allows new Lab Jobs on linux-lab. |
| `drain` | `drain linux-lab` | any | Cordons and evicts the Lab Jobs (DaemonSets stay). |
| `upgrade` | `upgrade linux-lab` | dedicated-worker | Brings the agent to the server's k3s version. |
| `rollback` | `rollback linux-lab` | any | Drains, uninstalls the agent, removes the drop-in and the ufw rules, and deletes the node. linux-lab stays a desktop. |
| `remove` | `remove linux-lab` | standalone | As `rollback`, once the mode is back at `standalone`. |

## Secrets and variables (environment `contabo-k3s`)

| Name | Kind | Reaches |
| --- | --- | --- |
| `LINUX_LAB_HOST`, `LINUX_LAB_SSH_PRIVATE_KEY` | secrets | every action (as in the desktop workflow) |
| `LINUX_LAB_SSH_HOST_KEY` | variable, optional | every action; pins linux-lab's host key |
| `SSH_PRIVATE_KEY`, `MK4_TERRAFORM_ROLE_ARN` | secret, variable | every action; the cluster's key and read-only state |
| `K3S_TOKEN` | secret | `join` and `upgrade` only |
| `CONTABO_*` | secrets | `restart` and `network` only |

## Order, the first time

1. Take a Contabo snapshot of linux-lab.
2. `preflight` and `plan`. Fix any blocker.
3. Pull request: `lab_worker.private_network = true`. After approval, a cluster apply.
4. Pull request: `linux_lab_mode: dedicated-worker`. After approval, `network`, then `join`, then `verify`.

Undo at any point with `rollback`, then a pull request back to `standalone` (and `private_network = false` if wanted).
Done so far (2026-12-17, owner's approval): preflight, one restart for the private network card, `private_network =
true` (#158) and the cluster apply, `dedicated-worker` mode. Not done: step 1, the snapshot, which is taken in the
Contabo control panel; `rollback` is the undo.
