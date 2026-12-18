# k3s on Contabo VPS

One small control-plane node, any number of workers and an optional HAProxy load balancer on Contabo VPS. The servers
are bought in the Contabo control panel; there is no list of them in this repository. At every plan Terraform reads
them from the Contabo account and takes their plan as their role, takes new ones over, points the web apps' hostname
at the load balancer, and records the servers as the Ansible inventory; Ansible installs the firewall, k3s and
HAProxy. There is no hosts file.

> **Status:** applied once (2026-11-30), with the nodes still listed by hand. Reading them from the account
> (`discover-nodes.sh`), the private network and the network-card restarts have not run against Contabo yet: run a
> plan and read it first.

## Add or remove a node

Nothing is listed by hand. [`terraform/nodes.auto.tfvars`](terraform/nodes.auto.tfvars) says which Contabo plans
(product ids) are nodes, and as what:

```hcl
plans = {
  V153 = "server" # Cloud VPS 4: the k3s control plane (exactly one)
  V166 = "agent"  # Cloud VPS 6 NVMe: the workers
}
region = "EU"
```

At every plan, Terraform's `external` data source runs [`discover-nodes.sh`](discover-nodes.sh), which lists the
servers in the Contabo account through its API (the Contabo provider has no data source that lists servers). A server
is a node when:

- it is in `region` and is not cancelled,
- its plan is a key of `plans`, whose value is its role (`server`, `agent`, or `lb` for HAProxy), and
- its display name in the control panel is empty, its `vmiNNNNNNN` name, or starts with `jithendar-`
  (`cluster_name`). A new server must also be running.

There must be exactly one `server`; the plan stops otherwise and says how many it found.

- **Add a node:** buy a server with one of those plans in the control panel, at the same location as the others (a
  private network spans one data center), wait until it runs, and run the workflow with `allow_new_servers`. Terraform
  takes it over, which **reinstalls** it, and writes its node name into its display name (`jithendar-worker-4`).
  Per-node labels go in `node_labels` in `nodes.auto.tfvars`; worker 4 (the former linux-lab VPS) is the example:
  [docs/contabo-worker-4.md](../docs/contabo-worker-4.md).
- **Node names** come from that display name, so a node keeps its name. A new server gets the lowest free number for
  its role (`master-N`, `worker-N`, `lb-N`) that no server in the account carries, cancelled ones included.
- **Remove a node:** give it a display name that does not start with `jithendar-` and run the workflow with
  `allow_cancel`: it is drained, then cancelled. Do not cancel it in the panel yourself; Terraform cancels it after the
  drain.
- **Keep a server out of the cluster,** such as one bought for something else: give it such a display name before
  the next run. The workflow also stops before taking over any server unless `allow_new_servers` is ticked, and its
  summary names the new nodes.
- **Change the control plane:** buy the new server, then rename the old one out, in the same run. The new one starts
  a new cluster, and the workers are reset and join it.

Then deploy: [from GitHub](#from-github) (after merging), or from your machine:

```bash
./reconcile.sh --plan   # what would be taken over or cancelled; changes nothing
./reconcile.sh          # do it (asks before applying; --yes skips the question)
```

The node name is the Kubernetes node name. `reconcile.sh` runs, in order:

1. **`terraform plan`**, which reads the servers (the workflow makes it, checks it, and passes it on with
   `--plan-file`).
2. **Drain** (`ansible/drain-removed.yml`): workers in the cluster that are no longer nodes are drained, k3s is
   uninstalled from them, and they are deleted from the cluster. Control-plane nodes are never drained. It reaches
   the servers on the addresses Contabo reports now (the plan's refreshed state), not the ones the last apply
   stored, so a server that moved data center or was reinstalled with a new address is still found.
3. **`terraform apply`** of that plan: takes over each new server, cancels each server that left, keeps the k3s
   nodes in the private network, and points the hostname at the load balancer.
4. **Private network cards** (`ansible/private-network.yml`): every node is looked at in parallel; a node in the
   network without its card yet is restarted through Contabo (`restart-instance.sh`), one at a time, and waited for
   until it has booted again; a card without its address gets it by netplan.
5. **Firewall** (`ansible/prepare.yml`): SSH by key only, and ufw on every node with the node-to-node ports open to
   the current nodes' public and private addresses only. Rules of removed nodes and old administrator ranges are
   deleted. apt on the nodes waits up to 10 minutes for the package lock, which a new or reinstalled server's own
   first-boot updates hold, instead of failing the k3s install.
6. **k3s control plane**, then **agents of a previous control plane** (`ansible/k3s-rejoin.yml`): when the master was
   replaced, the cluster is new; a worker whose copy of the server CA differs has k3s uninstalled so that it joins
   afresh.
7. **k3s on the workers** (`k3s.orchestration.site` from [k3s-ansible](https://github.com/k3s-io/k3s-ansible),
   `--limit agent`; the control plane was done in step 6): new workers join. k3s-ansible restarts each worker's k3s on
   every run, which takes seconds over the private network.
8. **HAProxy** (`ansible/load-balancer.yml`) on the node with role `lb`, if there is one.
9. **Check** (`ansible/verify.yml`): every node is Ready, and HAProxy runs.

## Load balancer

Contabo has no load balancer product, so the choice is one line in `nodes.auto.tfvars`:

| `load_balancer` | What carries the traffic | Needs |
|---|---|---|
| `"dns"` (set now) | Cloudflare round-robin DNS: one proxied A record per worker. Cloudflare picks one per request and retries another when a worker does not answer; no health checks. Free. Records for the hostname not made here (such as another cluster's) stay in the rotation until deleted at Cloudflare. | `cloudflare` set and `CLOUDFLARE_API_TOKEN` with Zone → DNS → Edit. |
| `"haproxy"` | The `lb` server runs HAProxy: TCP 80 and 443 to the workers, a worker leaving after 3 failed checks 5 s apart. | A plan with role `lb` in `plans` (one no other node has), and one such server. |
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
- **Plan, region and term are chosen in the control panel** when a server is bought, and cannot change in place. To
  resize or move a node, buy the new server and rename the old one out.
- **No reinstalls by accident.** Changing the image, SSH key or login would reinstall (wipe) every server, so
  Terraform applies them to servers it takes over only. A new SSH key reaches existing servers only if you install it.
- **The provider cannot list servers,** and fails to read one that is gone. Hence the external data source, and
  removal through Terraform rather than a cancellation in the panel.

## From GitHub

[`create-contabo-k3s.yml`](../.github/workflows/create-contabo-k3s.yml) (**Actions → Create Contabo k3s**) runs
only when started by hand on `master`. `plan` changes nothing; `apply` applies the plan it just showed, in three
stages: a **Control plane** job (`reconcile.sh --control-plane-only`: drain, `terraform apply`, network cards,
firewall, the k3s server, HAProxy), then one **Worker** job per worker of the plan, all at once (`reconcile.sh
--workers <name>`; a failed one does not stop the others and can be re-run on its own), then a **Check** job
(`reconcile.sh --check`). The jobs share `.github/actions/contabo-k3s-setup`; only the first may write the state.

Then an **Infrastructure** job applies [`../minikube-infrastructure`](../minikube-infrastructure), the Helm stack mk4
runs (cert-manager and Let's Encrypt, Istio with its gateway, Kiali, Prometheus, Grafana, Loki,
OpenTelemetry, Jaeger, local-path storage, CloudNativePG PostgreSQL, Valkey, Argo CD, Gatekeeper, KEDA, the GitHub
runners), to this cluster:

- **Its own state and variables:** `terraform/contabo-k3s-infrastructure.tfstate` (chosen at `terraform init`) and
  `vars/contabo-k3s.tfvars`. mk4's state, its variables and `create-mk-infrastructure.yml` are not touched; mk4 keeps
  its own workflow.
- **What differs from mk4:** the gateway is NodePorts behind HAProxy on each worker (`ansible/edge.yml`, applied after
  the stack: `reconcile.sh --edge`) instead of a Hetzner load balancer; the runner scale set is `contabo-k3s`
  (`runs-on: contabo-k3s`).
- **Public Grafana** is on, as on mk4: before the plan, the job makes sure Grafana runs and has the org `Public`
  (`scripts/grafana/public-org.sh`; Grafana does not start while `grafana_public` names a missing org), then the apply
  opens it. Cloudflare's WAF rule for `jithendar.com/grafana` is the human check for both clusters.
- **Tempo, PostgreSQL backups and Cloudflare Access** are each on once all their values are set in environment
  `contabo-k3s` ([below](#once-environment-and-secrets)); none of them is in a file. `infrastructure-features.sh`
  checks the R2 keys against their bucket (list, write and delete one object), writes the Secret, and hands the
  values to Terraform. Some of a feature's values without the others stop the job; the run's summary shows which
  features are on.
- **Reaching the API:** through an SSH tunnel to the control-plane node (`download-kubeconfig.sh --tunnel`), because
  the API only answers `ADMIN_CIDRS`.
- **What the job creates first,** as mk4 has them by hand: the applications' namespaces (for their database and Valkey
  credentials), cert-manager's Cloudflare token Secret, Grafana's admin login (`monitoring/monitoring-auth`, from the
  `MONITORING_AUTH_*` secrets), and the gateway's logins (`scripts/istio/gateway-basic-auth.py`; locked until the
  applications' own login Secrets exist here).
- **jithendar.com:** Cloudflare's round-robin sends part of the visitors to these workers, so once the gateway runs
  here they get this cluster's answer, which has no applications until they move here too.
- **The `scope` field:** `cluster and infrastructure` (the default: the infrastructure after the check),
  `infrastructure only` (no cluster jobs), or `cluster only`. With `plan`, the infrastructure is planned (after the
  namespaces and Secrets above are made) and nothing else changes.
- **Storage:** the stack's volumes name the `local-path` class. k3s's own storage is off and there is no default
  class: applications moved here should name `local-path` too.

Nothing has to run on your own machine: buy or rename servers in the Contabo control panel, edit
`terraform/nodes.auto.tfvars` on github.com if need be, keep the secrets below set, and start the workflow. Three boxes
guard `apply`:

- `allow_new_servers`: without it, a plan that takes over (reinstalls) a server stops. The summary names them.
- `allow_cancel`: without it, a plan that cancels a server stops.
- `allow_dns_takeover`: without it, a plan that points a hostname which already has DNS records elsewhere (A, AAAA or
  CNAME not made here, such as a live site) at this cluster stops. The plan's summary names the hostname.

When the plan changes anything at Cloudflare, it first checks that `CLOUDFLARE_API_TOKEN` may read the zone's DNS
records, its load balancers and the account's monitors, and names any permission the token lacks, before anything
changes. A plan that would cancel a server under one node name and take it over under another stops too.

This repository is public, so the run logs hide addresses, server names and instance ids: take them from the Contabo
control panel.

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
| `SSH_PRIVATE_KEY` | A private key **without a passphrase**. Servers taken over get its public half; Ansible logs in with it. |
| `ADMIN_CIDRS` | Your addresses, as a JSON list (`["203.0.113.4/32", "198.51.100.7/32"]`) or comma separated (`203.0.113.4/32,198.51.100.7/32`); a bare address gets `/32`, or `/128` for IPv6, and a bad entry stops the infrastructure job before Terraform, by its position (`admin-cidrs.py`). After a change, **Update IP allow-list** puts it on `/postgres`, `/redis` and RDP in a minute; the API's firewall follows at the next Create Contabo k3s run. Unset, the Kubernetes API is open to the internet. The infrastructure requires it: it is also who may reach `/postgres` and `/redis`. The `"admin"` list of [`ip-allow-list.json`](ip-allow-list.json), when it has entries, is used in its place (see [IP allow-list file](#ip-allow-list-file)). |
| `CLOUDFLARE_API_TOKEN` | Only with `cloudflare` set: see [Load balancer](#load-balancer) for its permissions. |
| `RUNNERS_GITHUB_APP_ID`, `RUNNERS_GITHUB_APP_INSTALLATION_ID`, `RUNNERS_GITHUB_APP_PRIVATE_KEY` | For the infrastructure: the runners' GitHub App, the same values as the secrets of environment `mk4` (environment secrets are not shared). |
| `CERT_MANAGER_CLOUDFLARE_TOKEN` | Optional, for the infrastructure: a Cloudflare token with Zone → DNS → Edit and Zone → Zone → Read on `jithendar.com`, for cert-manager's DNS-01 certificates. Unset, `CLOUDFLARE_API_TOKEN` is used, which can do more. |
| `MONITORING_AUTH_USERNAME`, `MONITORING_AUTH_PASSWORD` | Grafana's admin login (and `/prometheus`'s), written to Secret `monitoring/monitoring-auth`. An apply stops while neither these nor that Secret exist: Grafana does not start without it. Grafana keeps the password it first started with; changing these later does not change it. |

Optional features, each on once all its values are set (variables under **Settings → Environments → contabo-k3s →
Environment variables**, or `gh variable set NAME --env contabo-k3s -R $R`):

| Feature | Variables | Secrets | Before |
|---|---|---|---|
| Tempo: traces in R2 in place of Jaeger ([tempo README](../deploy/minikube/observability/tempo/README.md)) | `TEMPO_R2_BUCKET`, `TEMPO_RETENTION` (how long a trace is kept, in h/m/s, e.g. `720h`; your choice, no default) | `TEMPO_R2_ACCESS_KEY_ID`, `TEMPO_R2_SECRET_ACCESS_KEY` | An R2 bucket of its own and an **Object Read & Write** R2 API token for that bucket only (the README's steps 1-2). |
| PostgreSQL backups: base backups and WAL in R2 ([section 1](../docs/cloudflare-access-and-db-backups.md)) | `POSTGRES_BACKUP_R2_BUCKET`, `POSTGRES_BACKUP_RETENTION` (optional, e.g. `30d`; unset: `14d`) | `POSTGRES_BACKUP_R2_ACCESS_KEY_ID`, `POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY` | Likewise a bucket of its own: not mk4's, not Tempo's. |
| Cloudflare Access on the admin tools ([section 2](../docs/cloudflare-access-and-db-backups.md#2-cloudflare-proxy-and-access)) | `CLOUDFLARE_ACCESS_TEAM_DOMAIN` (`<team>.cloudflareaccess.com`), `CLOUDFLARE_ACCESS_AUDIENCES` (AUD tags, comma separated) | | The Zero Trust application (steps 2-5 there), with `/grafana` left out while Grafana is public. |

R2's account is variable `CLOUDFLARE_ACCOUNT_ID`, or else `cloudflare.account_id` in `terraform/nodes.auto.tfvars`.

Set one with `gh secret set NAME --env contabo-k3s -R $R` (it asks for the value), or in **Settings → Environments
→ contabo-k3s**. The AWS role for the state is the existing variable `MK4_TERRAFORM_ROLE_ARN`; the workflow limits
its session to this cluster's state object.

### IP allow-list file

[`ip-allow-list.json`](ip-allow-list.json) is the simple way to change who may connect:

```json
{
  "admin": ["203.0.113.4/32", "198.51.100.7/32"],
  "rdp": []
}
```

- `"admin"`: who may reach `/postgres`, `/redis` and the Kubernetes API. With entries, it replaces secret `ADMIN_CIDRS`.
- `"rdp"`: who may reach the desktop at `rdp.<domain>:3389`. With entries, it replaces secret
  `UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS`; empty, RDP uses the IPv4 entries of the admin list; `"disabled"` turns direct
  RDP off for everyone (below).
- A bare address is one host (`/32`, or `/128` for IPv6). Example addresses (192.0.2.x, 198.51.100.x, 203.0.113.x)
  are refused. An empty list leaves that list to its secret.

Merge a change to `master` and **Update IP allow-list** runs by itself: `/postgres`, `/redis` and RDP follow in about a
minute. The Kubernetes API's firewall follows at the next **Create Contabo k3s** run (its cluster stage).

#### Revoking RDP access (KAN-254)

RDP has three settings, and they behave differently:

| `"rdp"` in the file | Who gets in | **Update IP allow-list** | Next **Create Contabo k3s** (infrastructure) |
| --- | --- | --- | --- |
| a list (or the secret) | those addresses | rewrites the policy, reads it back, checks it: `updated` | writes the same list, checks it |
| `[]`, no secret | the admin list's IPv4 entries | the same, from the admin list: `updated` | the same |
| `[]`, no secret, no IPv4 admin entry | nothing is configured | **fails** while the policy still lets anyone in; never a revocation | removes the RDP listener, warns |
| `"disabled"` | nobody | closes port 3389 on the gateway to every address, reads it back, checks it: `revoked` | removes the RDP listener, route and policy, checks they are gone |

To take someone's access away, remove their address from `"rdp"` and merge, or write `"rdp": "disabled"` to turn
direct RDP off for everyone, and merge. The run's summary and the job outputs `rdp-mode` and `rdp-result` (`updated`,
`revoked`, `already-off`, `not-deployed`) say what happened. A run is green only when the policy read back from the
cluster does what the file says: the listed networks get through, every network it no longer holds and an address on
no list are turned away. A policy it cannot read, write or confirm, or an RDP listener without its policy, fails the
run, so a red run means access may not have changed. The checks live in `allow-list.py` (`rdp-intent`, `rdp-policy`,
`rdp-verify`) and are tested in `tests/test_rdp_revocation.py`; nothing prints an address, only counts.

Rollback: put the addresses back in `"rdp"` and merge; the policy gets its allow rule back. After a **Create Contabo
k3s** run has removed the listener (`rdp-result` then reads `not-deployed`), run it again with scope "infrastructure
only" to bring the listener back. The quick update never deletes the policy: deleting a DENY policy would open the
port.

This repository is public, so the addresses in the file are public too, and they stay in Git's history after you
remove them. Keep them in the secrets instead if that matters.

### kubectl access

The workflow keeps no kubeconfig (a public repository's artifacts can be downloaded). `download-kubeconfig.sh`
copies it from the control-plane node over SSH, into its own file pointed at the server's public address, with
cluster, user and context named `contabo-k3s`:

```bash
# Server address from the Terraform state (aws CLI), or given (Contabo control panel); --merge also adds it to
# ~/.kube/config (backed up first; the current context stays).
contabo-k3s/download-kubeconfig.sh -i ~/.ssh/<key>
contabo-k3s/download-kubeconfig.sh -i ~/.ssh/<key> <server-address>
contabo-k3s/download-kubeconfig.sh -i ~/.ssh/<key> --merge
KUBECONFIG=~/.kube/contabo-k3s.yaml kubectl get nodes
```

`<key>` is the private key of the `SSH_PRIVATE_KEY` secret. The script ends with `kubectl get nodes`; if the API does
not answer, this machine's address is not in `ADMIN_CIDRS`. Run it again after the control plane is rebuilt.

### Other repositories' workflows

The application repositories deploy to this cluster through the Kubernetes API, as on mk4, and each one signs in as
its own ServiceAccount with the same rights it had there. The API only answers `ADMIN_CIDRS`, so their workflows
reach it through an SSH tunnel, as their `.github/actions/contabo-k3s-api` does. The tunnel does not use the root key:
it logs in as user `kube-tunnel` ([`ansible/api-tunnel.yml`](ansible/api-tunnel.yml)), whose key can open a tunnel to
`127.0.0.1:6443` and nothing else (no shell, no command, no other port, no remote forwarding).

[`ci-access.yml`](ci-access.yml) lists the repositories, their ServiceAccounts and where each one's RBAC comes from.
**Actions → Contabo k3s CI access** (by hand, on `master`) sets them all up:

1. a new tunnel key, the only one `kube-tunnel` accepts afterwards;
2. each repository's RBAC files applied, its token Secrets created (`rotate_tokens` replaces them);
3. a tunnel as `kube-tunnel` with the new key, through which every token must sign in as its ServiceAccount;
4. `CONTABO_K3S_SSH_KEY`, `CONTABO_K3S_SSH_HOST`, `CONTABO_K3S_CA_DATA` and the tokens written into each repository
   as secrets (monitoring: into its environment `contabo-k3s`, made if missing, `main` only). For this it uses the
   runners' GitHub App (`RUNNERS_GITHUB_APP_*`), with a token limited to those repositories and to secrets and
   environments.

Run it once the cluster and its infrastructure exist (they make the namespaces, Argo CD and the dashboards'
ServiceAccount), again after the control plane is rebuilt (new address, new CA, no `kube-tunnel` yet), and after
adding a repository or an RBAC file to `ci-access.yml`. Until then those deploys stop with "not set" or cannot connect.

The RBAC files also cover what a person applied by hand on mk4 and a repository's own CI must not apply. For
jithendar.com that is `kubernetes/flow-runs-10-access.yaml` (the flow-run pods' and the SEO agent's ServiceAccounts
and the agent's Role). Without it, its deploy stops with "ServiceAccount jithendar/flow-runner does not exist".

## Running from your own machine

| Need | How |
|---|---|
| Tools | `terraform` (1.10+), `ansible-playbook` (2.16+) with Python `netaddr`, `curl`, `jq`, `uuidgen`. The collections in `ansible/requirements.yml` are installed by `reconcile.sh`. |
| Contabo API | `CNTB_OAUTH2_CLIENT_ID`, `CNTB_OAUTH2_CLIENT_SECRET`, `CNTB_OAUTH2_USER`, `CNTB_OAUTH2_PASS` in the environment (the four values above). |
| State | AWS credentials for the S3 bucket in `terraform/_versions.tf` (key `terraform/contabo-k3s.tfstate`). |
| Join secret | `export K3S_TOKEN=...`, the same value as the workflow's secret. |
| SSH | The key loaded (`ssh-add ~/.ssh/<key>`) and `export TF_VAR_ssh_public_key="$(ssh-keygen -y -f ~/.ssh/<key>)"`. |
| Access | `export ADMIN_CIDRS=203.0.113.4/32`, the same value as the secret: each run sets the API rules to what it was given. |
| Cloudflare | `export CLOUDFLARE_API_TOKEN=...`, only with `cloudflare` set. |

This run also adds a `k3s-ansible` context to your kubeconfig and makes it current.

## Worker 3 desktop

Worker 3 (node `worker-3`, `jithendar-worker-3` in the control panel) can also carry a private Ubuntu GNOME desktop, reached with RDP through an SSH tunnel, while it
stays a k3s worker. Its own manual workflow (Worker-3 desktop) installs, checks and removes it
and never provisions or reconciles: [docs/contabo-worker-desktop.md](../docs/contabo-worker-desktop.md), and the
role's design in [ansible/roles/linux_desktop](ansible/roles/linux_desktop/README.md).

## Security audit

`security-audit.sh` (workflow **Security audit (Contabo k3s)**, by hand) looks at each node over SSH and changes
nothing: accounts with uid 0, a login shell or a usable password, root's last password change, SSH settings, every
account's authorized keys against `SSH_PRIVATE_KEY` (kube-tunnel's by its limits), successful SSH logins by key,
cron files, timers and units not from a package, `/etc/ld.so.preload`, core packages against their checksums, files in
`/usr/bin` and `/usr/local/bin` not from a package, the k3s binary against k3s's published checksum, k3s's auto-deploy
and static pod manifests, processes from temporary folders, deleted files or with miner names, and listening ports.
With an admin kubeconfig it also lists who is bound to cluster-admin, long-lived ServiceAccount tokens, privileged and
host pods, DaemonSets, static pods and admission webhooks. Lines marked LOOK are for a person to check. Written after
Contabo's notice of 2026-12-17 about master-1 and workers 1 to 3.

## Rotating credentials

After Contabo's notice of 2026-12-17 (master-1 and workers 1 to 3 may have been reachable in its November incident;
the security audit of 2026-12-18 found no sign of unknown access), the credentials kept on or for those servers are
replaced in this order. Passwords and keys never go in chat, Git or logs: workflows make them and keep them in
secrets.

1. **In the Contabo Customer Control Panel (by a person):** the servers' root passwords (no server takes password
   logins, but Contabo advises it), then the API password and, where the panel offers it, a new client secret; then
   `CONTABO_API_PASSWORD` and `CONTABO_CLIENT_SECRET` of environment `contabo-k3s` (`gh secret set NAME --env
   contabo-k3s -R $R`).
2. **The root SSH key:** **Actions → Rotate the root SSH key (Contabo k3s)**, `check` first, then `rotate`
   ([`rotate-ssh-key.sh`](rotate-ssh-key.sh)). Every node in the state gets the new key, worker-3 included; the old
   one is taken out only after `SSH_PRIVATE_KEY` holds the new one. The next Create Contabo k3s apply updates
   Contabo's copy of the public key, and the next `apply` of the Lab browser proxy replaces its VM (same address and
   password), since that VM takes the same key. If a `rotate` run stops partway, see
   [Resuming an interrupted rotation](#resuming-an-interrupted-rotation).
3. **The API tunnel key and the CI tokens:** **Actions → Contabo k3s CI access** with `rotate_tokens`
   ([above](#other-repositories-workflows)). The tunnel key's public half and the tokens live on master-1; the old ones
   stop working.
4. **Keys made at other services (by a person, then an apply):** roll each at its service, set the new value in
   environment `contabo-k3s`, and run Create Contabo k3s with the infrastructure so the cluster's Secrets follow:
   `TEMPO_R2_*`, `POSTGRES_BACKUP_R2_*`, `LAB_TOOL_CACHE_R2_*` (Cloudflare R2), `CLOUDFLARE_API_TOKEN`,
   `CERT_MANAGER_CLOUDFLARE_TOKEN` (Cloudflare), `LAB_RESEARCH_LITELLM_KEY` (LiteLLM),
   `RUNNERS_GITHUB_APP_PRIVATE_KEY` (the App's settings on GitHub; the runners' environment `mk4` too).
5. **Passwords inside the cluster:** the applications' database and cache logins and Grafana's admin password each
   need their application changed with them (Grafana keeps the password it first started with), so each is a change
   of its own, planned with its application.
6. **`K3S_TOKEN`, last, in a planned window:** every node's k3s is restarted with the new token, so it is a change of
   its own, never part of the steps above.

### Resuming an interrupted rotation

`rotate` writes its state to variable `SSH_ROTATION_STATE` of environment `contabo-k3s` before it saves the new key:
the original and the new public key (never a private key) and each node's status, `pending`, `revoked` or `gone`. A
node turns `revoked` only after its files hold no original key, the original key no longer logs in (in the first run)
and the new key does. The variable is deleted once every node is `revoked` or `gone`. While it is set:

1. **Look at the last run's log:** each node that failed has a `LOOK` line, and the run ends with every node's
   status. Fix what stopped those nodes (one that is down, a full disk, a changed file).
2. **Run Actions → Rotate the root SSH key with `rotate` again.** It starts nothing new; it compares
   `SSH_PRIVATE_KEY` with the state:
   - the new key: it takes the original key out of each node still `pending`, checks each one, and deletes the
     variable when none is left;
   - still the original key (the save never happened): it takes the new key out of every node again and deletes the
     variable; then `rotate` starts a fresh rotation;
   - neither: it touches nothing. Someone changed the secret by hand: put back the key that matches the state (the
     log names both fingerprints), or follow step 4.
3. **Repeat step 2** until it ends with `rotation done`. A retry never undoes a node that is already `revoked`.
   `check` refuses while a rotation is pending.
4. **By hand, only when a node cannot be reached at all:** with the new key, remove the original key's line from
   `/root/.ssh/authorized_keys` and `/home/ubuntu/.ssh/authorized_keys` on that node, then run `rotate` again so it
   checks the node and clears the state. A node that was destroyed and left the cluster's Terraform state is marked
   `gone` and does not hold the rotation up.

## What to know

- **Plans.** The keys of `plans` are Contabo product ids; the table is under "Create a new instance" at
  [api.contabo.com](https://api.contabo.com/). V153 is Cloud VPS 4 (4 vCPU, 8 GB RAM, 100 GB SSD); V166 is Cloud
  VPS 6 NVMe, the workers' plan.
- **Image.** `image_id` is Contabo's standard Ubuntu 24.04 image (`ubuntu-24.04` in `cntb get images`).
- **Network.** With `private_network = true`, Terraform creates a Contabo private network (`<cluster_name>-k3s`) and
  keeps every k3s node in it. k3s then uses the private addresses (`--node-ip`; the agents join the server there),
  keeping the public ones as external addresses (`--node-external-ip`), and pod traffic between nodes runs over
  flannel's default VXLAN, unencrypted, as on mk4: the network is the account's own, and traffic inside the Istio mesh
  is mTLS anyway. A network lies in one data center, so buy every node at the same location; a server elsewhere stops
  the apply with that message. Without it, the nodes use their public addresses and pod traffic runs inside flannel's
  WireGuard tunnels. Switching between the two, `ansible/flannel-backend.yml` stops k3s on a node that still has
  WireGuard's interface and removes it before k3s starts again. ufw limits the node ports to the nodes either way;
  k3s-ansible's own firewall rules are off (`manage_firewall: false`): they open those ports to everyone.
- **SSH** is open to the internet, keys only, because GitHub's runners have no fixed address. Ansible logs in as
  `root` (`ssh_user`).
- **The edge.** k3s's own Traefik, ServiceLB and local-path storage are off: the infrastructure stage installs its
  own. k3s's metrics-server stays, and the stack installs none here (`metrics_server = false`). The Istio ingress
  gateway runs on NodePorts 31080/31443, and HAProxy on every worker (`ansible/edge.yml`) listens on 80 and 443 and
  forwards there with the PROXY protocol header the gateway requires, as mk4's Hetzner load balancer does. The load
  balancer (Cloudflare, or the `lb` server) sends traffic to those 80/443.
- **One control-plane node.** If it is down, running workloads keep serving but nothing is rescheduled. Back up
  `/var/lib/rancher/k3s/server` on it. The plan stops with zero or several.
- **Removing a worker** needs the cluster to have room for its pods; the drain waits five minutes per node and the
  run stops if it cannot finish, before anything is cancelled.
- **k3s-ansible restarts the server on every run** (`state: restarted`), so every run with the cluster stage restarts
  the API server. `ansible/admission-guard.yml` runs first and stops the run when a ValidatingAdmissionPolicy would
  keep k3s from starting again (`startup-blockers.py`). `ansible/server-ready.yml` runs after the restart and needs
  `/readyz` to answer for 30 s in a row: k3s-ansible itself only waits for the port, which a k3s in a restart loop
  opens every few seconds.

### k3s server restarts in a loop

`kubectl` alternates between `connection refused` and `apiserver not ready`, and the k3s log on master-1 ends in
`level=fatal msg="failed to start controllers: ... failed to update crd 'addons.k3s.cattle.io': ... is forbidden:
ValidatingAdmissionPolicy '<name>' denied request: failed to configure policy: failed to find resource referenced by
paramKind"`. That policy takes its parameters from a CRD and has `failurePolicy: Fail`. While the API server starts it
cannot read that CRD yet, so the policy refuses every write it matches, and k3s exits when its own CRD update is
refused. systemd starts it again 5 s later, and the same thing happens. On 2026-12-01 Gatekeeper's generated policies
did this for 13 minutes (84 restarts); Gatekeeper no longer generates them (`deploy/minikube/gatekeeper/values.yaml`).

To get the API back, switch the API server's ValidatingAdmissionPolicy check off on master-1 and restart k3s:

```bash
mkdir -p /etc/rancher/k3s/config.yaml.d
printf 'kube-apiserver-arg+:\n  - disable-admission-plugins=ValidatingAdmissionPolicy\n' \
  > /etc/rancher/k3s/config.yaml.d/90-no-vap.yaml
systemctl restart k3s
```

This switches off **every** ValidatingAdmissionPolicy, practice-programming's sandbox policies included, so remove the
cause straight away: delete or fix the policy (for Gatekeeper's, run the workflow with scope "infrastructure only").
The next run with the cluster stage then deletes `90-no-vap.yaml` once `admission-guard.yml` finds no blocking policy,
and its restart turns the check back on.

## Layout

| Path | Contents |
|---|---|
| `terraform/nodes.auto.tfvars` | Which plans are nodes and their roles, the region, load balancer choice and image. |
| `terraform/nodes.tf` | The servers read from the account (`data "external" "servers"`), one `contabo_instance` per node, the SSH key secret. |
| `terraform/cloudflare.tf` | The hostname's DNS records (round robin or HAProxy) or Cloudflare load balancer, monitor and pool. |
| `terraform/private_network.tf` | The Contabo private network of the k3s nodes, and their private addresses. |
| `terraform/inventory.tf` | `ansible_host` / `ansible_group` resources: the inventory, with each node's k3s arguments. |
| `terraform/tests/` | `terraform test` with mock providers. |
| `ansible/terraform_provider.yml` | Dynamic inventory that reads those resources from the Terraform state. |
| `ansible/ansible.cfg` | SSH pipelining and one connection per server for the whole run: fewer round trips per task. |
| `ansible/prepare.yml`, `ansible/drain-removed.yml`, `ansible/verify.yml` | SSH and firewall on every server; drain and k3s removal of removed workers; check that the nodes are Ready and HAProxy runs. |
| `ansible/private-network.yml`, `ansible/k3s-rejoin.yml`, `ansible/flannel-backend.yml` | Private network cards and addresses; resetting workers of a replaced control plane; leaving flannel's WireGuard backend for VXLAN. |
| `ansible/admission-guard.yml`, `startup-blockers.py`, `ansible/server-ready.yml` | Before the server restart: stop on admission policies that would keep k3s from starting, remove the emergency file; after it: the API stays up (see k3s server restarts in a loop). |
| `ansible/load-balancer.yml`, `ansible/templates/haproxy.cfg.j2` | HAProxy on the `lb` server. |
| `ansible/edge.yml`, `ansible/templates/edge-haproxy.cfg.j2` | HAProxy on every worker: 80/443 to the Istio gateway's NodePorts with the PROXY protocol. |
| `ansible/group_vars/` | `k3s_cluster.yml`: k3s version, join secret, `ADMIN_CIDRS` (from the environment). `lb.yml`: who may reach HAProxy, PROXY protocol. `all.yml`: `ssh_cidrs`. |
| `ansible/desktop.yml`, `ansible/roles/linux_desktop/`, `desktop-session-test.sh` | The worker 3 desktop (see [Worker 3 desktop](#worker-3-desktop)); run only by `contabo-worker-desktop.yml`. |
| `reconcile.sh` | The nine steps above (`--control-plane-only`, `--workers`, `--check`, `--edge`: the workflow's stages). `--help` lists what it needs. |
| `../.github/actions/contabo-k3s-setup` | Terraform, Ansible, the SSH key and state credentials for each workflow job. |
| `discover-nodes.sh`, `restart-instance.sh`, `contabo-api.sh` | The nodes among the servers in the account (run by Terraform); restarting a server through Contabo; their shared API calls. |
| `download-kubeconfig.sh` | Copies the kubeconfig to your machine (see kubectl access). |
| `ci-access.yml`, `ci-access-config.py`, `ansible/api-tunnel.yml` | Other repositories' access to the API (see Other repositories' workflows): who gets what, its check, the tunnel-only SSH user. |
| `test-contabo-scripts.sh` | Test of those scripts against fake Contabo API, ssh, aws and kubectl. |
| `test-playbooks.sh` | Pull-request test of the playbooks, firewall rules and HAProxy, on a throwaway runner. |
