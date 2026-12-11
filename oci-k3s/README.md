# k3s workers on Oracle Cloud (Always Free)

One Arm instance on Oracle Cloud Infrastructure's Always Free tier joins the Contabo k3s cluster
([../contabo-k3s](../contabo-k3s/README.md)) as a worker, holds PostgreSQL on a block volume of its own, and runs
Claude Code as a Remote Control session. Nothing here is applied by a workflow: `apply.sh` is run by a person.

- **Terraform** (`terraform/`, state `terraform/oci-k3s.tfstate` in the same S3 bucket as the Contabo cluster): a VCN
  with a public subnet, one `VM.Standard.A1.Flex` instance (2 OCPUs, 12 GB, Ubuntu 24.04 aarch64, 80 GB boot volume),
  a 100 GB block volume, and the Ansible inventory (groups `agent` and `oci`).
- **Ansible** (`ansible/`, run from `../contabo-k3s/ansible` with both inventories): SSH and Oracle's firewall rules,
  the data volume, a WireGuard link `wg-k3s` to every Contabo node, the k3s agent (k3s-ansible, as for the Contabo
  workers), a check, and Claude Remote Control.

## Always Free

The variables refuse anything past Oracle's limits (docs.oracle.com, Always Free Resources, as of December 2026): in
the tenancy's **home region** only, 2 OCPUs and 12 GB of A1 in total (one instance, or two that share them), and 200 GB
of boot and block volumes in total (80 + 100 here). Out-of-home-region instances, more OCPUs or more storage are
billed. Oracle may **reclaim an idle Always Free instance** (under 20% CPU, network and memory over 7 days); k3s and
PostgreSQL keep it busy, but watch its load. "Out of host capacity" when creating means
Oracle has no free Arm capacity in that availability domain right now: set `availability_domain` to 2 or 3, or try
again later.

## Before you start

Once, on the machine that runs `apply.sh` (none of this goes into the repository, which is public):

1. **API key:** `oci setup config` (OCI CLI), or Console → Profile → API keys → Add API key; keep
   `~/.oci/config` with profile `DEFAULT`. Without the file: `TF_VAR_user_ocid`, `TF_VAR_fingerprint` and
   `TF_VAR_private_key` (the PEM itself).
2. **Tenancy:** `export TF_VAR_tenancy_ocid=ocid1.tenancy....` (Console → Profile → Tenancy).
3. **Home region:** set `region` in `terraform/oci.auto.tfvars` (Console → Profile → Tenancy → Home region, e.g.
   `ap-hyderabad-1`). It is `CHANGE-ME` until then, which Terraform refuses.
4. **The Contabo cluster's own settings:** the SSH key in ssh-agent and `TF_VAR_ssh_public_key` (the same key as for
   `contabo-k3s`), `K3S_TOKEN` (the join secret), AWS credentials for the S3 state.

## Apply

```bash
oci-k3s/apply.sh --plan   # what would be created; changes nothing
oci-k3s/apply.sh          # shows the plan, asks, creates, then joins the node
oci-k3s/apply.sh --ansible-only   # configure the existing node again (after any Contabo node change, below)
```

The node is `oci-1` in Kubernetes, with labels `node.jithendar.com/provider=oci` and
`topology.kubernetes.io/region=<region>`, and the taint `node.jithendar.com/dedicated=postgres:NoSchedule`: only
PostgreSQL runs there, plus DaemonSets that tolerate every taint. Remove the taint in
`oci.auto.tfvars` to let any pod with an arm64 image land there.

**How it reaches the cluster.** The Contabo nodes talk over their private network (flannel's VXLAN), which an OCI
instance cannot join. Each Contabo node and the OCI node get a WireGuard interface `wg-k3s` (UDP 51871, not flannel's
51820); the OCI node's k3s address is its WireGuard address (10.200.0.1), and it reaches the Contabo nodes at their
private addresses through the link. Flannel's VXLAN then runs inside WireGuard. On the Contabo nodes ufw allows the
port from the OCI node's public address and everything that arrives on `wg-k3s`; on the OCI node, Oracle's image
rejects everything but SSH (`/etc/iptables/rules.v4`), so `prepare-oci.yml` lets the link and the pod and service
networks in and stops rejecting forwarded packets. The OCI security list allows SSH and the WireGuard port only.

## Claude Remote Control

`claude-remote-control.yml` installs Claude Code (Anthropic's installer, stable channel) for user `claude` and runs
`claude remote-control --name oci-1` in `/home/claude/work` as the systemd service `claude-remote-control`, restarted
whenever it stops. It cannot sign in by itself; once, after the first apply:

```bash
ssh ubuntu@<public address>           # terraform -chdir=oci-k3s/terraform output nodes
sudo -iu claude
cd ~/work && claude                   # /login with your Claude account, trust the folder, then /exit
claude remote-control                 # once by hand: answer its first question, then Ctrl-C
exit
sudo systemctl restart claude-remote-control
```

The session then shows as `oci-1` in claude.ai/code and the Claude app. Until the sign-in the service retries every
minute. User `claude` has no sudo and no cluster access; give it what you want it to do there.

## Move PostgreSQL to OCI

`postgres-cluster` (CloudNativePG, namespace `postgres-db`) moves in place: same name, Secrets and addresses, so no
application changes. Each instance is rebuilt on the OCI node by streaming from the running primary, then the primary
switches over. Writes stop only for the switchover (seconds). Needs the `cnpg` kubectl plugin and the OCI node Ready.

1. **Backup first:** check that last night's backup to R2 completed (`kubectl -n postgres-db get backups`), and take
   one now: `kubectl cnpg backup postgres-cluster -n postgres-db --method plugin --plugin-name barman-cloud.cloudnative-pg.io`.
   Wait for it to be `completed`.
2. Note which instance is primary: `kubectl cnpg status postgres-cluster -n postgres-db`.
3. Uncomment `postgres_placement` in `minikube-infrastructure/vars/contabo-k3s.tfvars` and apply the stack (the
   "Create Contabo k3s" workflow, or `terraform apply -var-file=vars/contabo-k3s.tfvars` in `minikube-infrastructure`).
   The operator starts a rolling update: the **replica** restarts and stays `Pending`, because its volume is on a
   Contabo worker. The primary keeps serving. PgBouncer moves to OCI.
4. Rebuild the replica on OCI: `kubectl cnpg destroy postgres-cluster <replica number> -n postgres-db`. The operator
   makes a new instance on `oci-1` and copies the data from the primary over the WireGuard link. Wait until
   `kubectl cnpg status` shows it streaming and caught up.
5. Switch over to it: `kubectl cnpg promote postgres-cluster <new instance> -n postgres-db`. The old primary becomes a
   replica and, restarting with the new placement, goes `Pending` too.
6. Rebuild that one: `kubectl cnpg destroy postgres-cluster <its number> -n postgres-db`. Both instances are now on
   `oci-1`. Check the applications, and that the next scheduled backup completes.

Never `destroy` the only running instance or the primary. The old instances' volumes stay on the Contabo workers
(`local-path` keeps released volumes): `kubectl get pv | grep postgres-db`. Delete those PVs, and their folders under
`/var/local-path-provisioner` on the workers, a week or so after the move, once you are sure you will not go back.

**Going back:** comment `postgres_placement` out again, apply, and do steps 4 to 6 the other way round (the new
instances come back on Contabo workers). **If the OCI node is lost** (reclaimed, or its volume), comment
`postgres_placement` out and recover from the R2 backup onto the Contabo workers: a CloudNativePG cluster bootstrapped
with `recovery` from the ObjectStore `postgres-cluster-backups` (CloudNativePG's documentation, Recovery).

What changes: PostgreSQL is now far from the applications on Contabo (EU) unless the home region is also in Europe:
every query pays the round trip, which matters for chatty applications. Both instances share one node and one volume,
so the node is a single point of failure; the R2 backups (daily base backup plus continuous WAL) are the recovery path.

## Remove a Contabo worker

**Probably yes, one worker, once PostgreSQL has moved,** with two conditions. The control plane cannot go (there is
exactly one). Which worker and whether the other two have room cannot be read from this repository (the servers are
read from the Contabo account), so check first:

```bash
kubectl describe nodes | grep -A 8 'Allocated resources'   # requests per worker: the other two must take one's share
kubectl get pv -o custom-columns=NAME:.metadata.name,CLAIM:.spec.claimRef.name,NS:.spec.claimRef.namespace,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0] | grep -v postgres-db
```

1. **Valkey needs as many workers as pods** (required anti-affinity, `redis_replicas = 3`), and the OCI node's taint
   keeps it off OCI. Set `redis_replicas = 2` in `minikube-infrastructure/vars/contabo-k3s.tfvars` and apply first. With
   two pods a lost worker no longer fails over on its own (`minikube-infrastructure/README.md`, Redis).
2. **Pick the worker** whose `local-path` volumes (Valkey's, Prometheus, Loki, Grafana, pgAdmin) are fewest or easiest
   to lose. Those volumes stay on that worker: after the drain their pods stay `Pending`. Delete each such PVC (and its
   pod) so that it is made again, empty, on another worker, or copy the data first if you need it.
3. Rename the worker in the Contabo control panel to a name that does not start with `jithendar-`, and run the "Create
   Contabo k3s" workflow with `allow_cancel` (`../contabo-k3s/README.md`, Add or remove a node). It is drained, then
   cancelled; Contabo bills it until its contract ends. The OCI node is left alone (its label).
4. Run `oci-k3s/apply.sh --ansible-only`: it drops the removed worker from the WireGuard link and its firewall rule.

The web edge loses one of its Cloudflare records (one per worker); the other workers keep serving.

## What to know

- **After any Contabo node change** (added, replaced, reinstalled): run `apply.sh --ansible-only`. A new or reinstalled
  Contabo node has no WireGuard link until then, so pods there cannot reach PostgreSQL. **A new Contabo control plane**
  is a new cluster: on the OCI node run `sudo /usr/local/bin/k3s-agent-uninstall.sh` first (PostgreSQL's data on the
  data volume stays), then `apply.sh --ansible-only`.
- **arm64:** only images published for arm64 can run on the OCI node (CloudNativePG's PostgreSQL and PgBouncer images
  are).
- **Data volume:** Terraform refuses to destroy it (`prevent_destroy`), and `prepare-oci.yml` formats it only when it
  has no file system, so a rebuilt instance gets its data back. k3s starts only once it is mounted.
- **Remove the OCI node:** move PostgreSQL back first, then `kubectl drain oci-1 --ignore-daemonsets
  --delete-emptydir-data` and `kubectl delete node oci-1`. To delete it for good, remove the volume's
  `prevent_destroy` and `terraform destroy` in `terraform/`. On each Contabo node, `sudo systemctl disable --now
  wg-quick@wg-k3s` and delete `/etc/wireguard/wg-k3s.conf` (the playbooks need an OCI node to run).
- `../contabo-k3s/ansible/drain-removed.yml` skips nodes labelled `node.jithendar.com/provider=oci`: they are not in the
  Contabo account, and the Contabo reconcile would otherwise drain them as removed workers.

## Layout

| Path | What it does |
|------|--------------|
| `apply.sh` | Terraform plan and apply, then the playbooks below in order. |
| `terraform/oci.auto.tfvars` | The instances (size, volumes, WireGuard address, labels, taints) and the home region. |
| `terraform/network.tf`, `instances.tf` | VCN, subnet, security list; the instance, its data volume and attachment. |
| `terraform/inventory.tf` | The Ansible inventory: host variables, k3s agent arguments. |
| `terraform/tests/` | `terraform test` with mock providers (the Always Free limits, the inventory). |
| `ansible/prepare-oci.yml` | SSH, Oracle's firewall rules, the data volume. |
| `ansible/wireguard.yml`, `templates/wg-k3s.conf.j2` | The WireGuard link and the Contabo firewall rules for it. |
| `ansible/verify-oci.yml` | The OCI nodes are Ready and labelled. |
| `ansible/claude-remote-control.yml`, `templates/claude-remote-control.service.j2` | Claude Code and its service. |
| `test-ansible.sh` | Syntax check and template rendering (CI: `.github/workflows/check-oci-k3s.yml`). |
