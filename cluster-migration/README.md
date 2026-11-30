# Cluster migration: Hetzner (`mk4`) → Contabo (`contabo-k3s`)

Hetzner keeps serving until the cutover in phase 3; nothing here deletes it before phase 4. Reusable: for the next
move, edit [`migrate.conf`](migrate.conf) (`FROM`, `TO` and the lists) and the secrets of environment
`cluster-migration`, then follow the same phases.

## How the move works

| What | How it reaches the new cluster |
|---|---|
| Platform: Istio, cert-manager, CloudNativePG, Valkey, monitoring, Argo CD, KEDA, Gatekeeper, … | **Create Contabo k3s** (scope "cluster and infrastructure"): `minikube-infrastructure/` with `vars/contabo-k3s.tfvars` |
| Applications: jithendar.com, practice, moks-rag, dashboards | Their own pipelines from Git, pointed at the new cluster |
| Hand-made Secrets, namespace labels, databases, volume contents | Workflow **Migrate cluster** ([`migrate.sh`](migrate.sh)), driven by [`migrate.conf`](migrate.conf) |

**Migrate cluster** runs one step per run (Actions → Migrate cluster → Run workflow, branch master):

| Step | What it does |
|---|---|
| `check` | Read-only: both clusters, images built for the new CPU type, namespaces and their labels, Secrets, databases, volumes, the stop list |
| `secrets` | Adds the namespace labels the new cluster lacks (Istio injection, Pod Security), creates missing namespaces for Secrets, copies the Secrets. `force` overwrites Secrets already there |
| `stop old` / `stop new` | Stops what `STOP` lists on that cluster: Argo CD auto-sync off, CronJobs suspended, KEDA paused, Deployments and StatefulSets at 0. Waits up to 10 minutes for running pods and Jobs |
| `databases` | Dumps `DATABASES` on the old cluster and restores them on the new one. A database that already has data there is restored beside it and swapped in; the old copy stays as `<db>_before_<time>` |
| `volumes` | Copies `VOLUMES` (tar, in checked 2 MB pieces); their applications must be stopped on both clusters |
| `start old` / `start new` | Puts back exactly what `stop` changed there |
| `compare` | Workloads of the old cluster that are missing or not ready on the new one |

`items` limits `stop` and `start` to some `STOP` entries, e.g. `rag/deployment/litellm monitoring/deployment/grafana`.
`stop` writes the value it changed on the object itself (annotation `cluster-migration/stopped`), so any later run
puts it back. Copies pass through the runner and are deleted with it.

From a terminal it is the same script with your kubectl contexts: `cluster-migration/migrate.sh --help`.

### Environment `cluster-migration` (once)

Settings → Environments → New environment `cluster-migration`, deployment branches: master only. Then:

| Name | Kind | Value |
|---|---|---|
| `FROM_KUBECONFIG` | secret | The old cluster's kubeconfig, certificates inline (for mk4: the content of `kubeconfig-hetzner.yaml`) |
| `TO_KUBECONFIG` | secret | The new cluster's kubeconfig (for Contabo: the content of `~/.kube/contabo-k3s.yaml`, from `contabo-k3s/download-kubeconfig.sh`) |
| `SSH_PRIVATE_KEY` | secret | The same key as in environment `contabo-k3s` |
| `TO_SSH_USER` | variable | `root`: Contabo's API answers only `ADMIN_CIDRS`, so the runner reaches it through SSH to the control-plane node |

A new control plane has new certificates: update `TO_KUBECONFIG` after the cluster is rebuilt.

## Phase 0: before anything moves (Hetzner keeps running)

1. **Images for both CPU types.** Contabo is amd64, Hetzner arm64. `check` lists the images built for arm64 only:
   `moks-cms`, `moks-cms-runner` (moks-cms `ci-moks-cms.yml`), `practice-executor`, `practice-catalog`
   (practice-programming `ci.yml`) and `moks-rag-api` (moks-rag `build-and-deploy.yaml`). Build amd64 and arm64 until
   Hetzner is gone.
2. **moks-rag storage:** `hcloud-volumes` does not exist on Contabo (only `local-path`): moks-rag
   `deploy/k8s/bge-m3.yaml` and `deploy/argocd/qdrant-values.yaml`.
3. **The platform** on Contabo: **Create Contabo k3s**, scope "cluster and infrastructure".
4. **Application pipelines:** jithendar.com, practice-programming, moks-rag and monitoring deploy to mk4. Their
   Contabo access comes from **Contabo k3s CI access** (`contabo-k3s/ci-access.yml`: an SSH tunnel as `kube-tunnel`
   and their own ServiceAccounts); each repository's own change switches its deploy to Contabo.

## Phase 1: build the new cluster (no downtime)

1. `check`, then `secrets`. Run `secrets` **before** the platform Terraform's first full apply: Terraform reads
   `istio-ingress/gateway-basic-auth`, and it writes database credentials into `jithendar`, `rag` and `moks-sre`.
2. The platform (phase 0, step 3), then the applications.
3. `stop new` straight away. The new site's worker must not run jobs while Hetzner still serves: e-mail, flow runs, and
   backups into the **same R2 bucket**.

`check` should now show the databases and volumes as `ok`.

## Phase 2: trial run (no downtime for the site)

1. `databases`: a copy while Hetzner keeps running.
2. `stop old` with items `argocd/application/moks-rag-stack argocd/application/moks-rag-qdrant rag/deployment/open-webui rag/statefulset/qdrant monitoring/deployment/grafana`.
   Grafana, Open WebUI and article search are down on Hetzner meanwhile (about 20 minutes).
3. `volumes`, then `start old` (no items: it starts only what `stop` stopped).
4. `start new` with items `jithendar/scaledobject/jithendar-com rag/deployment/litellm rag/deployment/rag-api rag/statefulset/qdrant monitoring/deployment/grafana`
   (the web side only, no worker), then `compare`.
5. Test the site without DNS: `curl --resolve jithendar.com:443:<worker address> https://jithendar.com/`, the admin
   sign-in, images from R2, Grafana's Public org. Then `stop new`.

## Phase 3: cutover (site down about 30–45 minutes)

1. `stop old`: the site goes down here; waits for running flow Jobs (up to 10 minutes).
2. `stop new`, `databases`, `volumes`, `start new`, `compare`.
3. **Smoke tests,** as in phase 2.
4. **DNS:** remove the Hetzner record (load balancer `mk4-edge`) from `jithendar.com` at Cloudflare, so only the
   Contabo workers' records stay (Create Contabo k3s, `load_balancer = "dns"`). Point `www` and the DNS-only
   `postgres.` / `redis.` names at the workers too.
5. **Pipelines:** every application deploys to Contabo only from now on (phase 0, step 4).
6. **Clean-up:** after checking, drop the `_before_` databases on Contabo.

**Rollback** (until phase 4): point DNS back, then `start old`. Anything written on Contabo meanwhile is lost.

## Phase 4: destroy Hetzner (after a few quiet days)

1. **Last archive:** a backup of every database (`cluster-migration/backup.sh` with the mk4 context). It includes
   `registry` and `shipping`, which are not restored anywhere.
2. **Delete the Hetzner side:** servers, the load balancer `mk4-edge` and its volumes.
3. **Remove what points at it:** the `mk4` kubectl context, the `MK4_*` secrets and variables, Cloudflare records still
   pointing at Hetzner, the state file `terraform/k3s-mk4.tfstate`, and `FROM_KUBECONFIG`.

## Deliberately not moved

| What | Why |
|---|---|
| Prometheus, Loki, Alloy, Jaeger data | History only; the new cluster starts collecting at once |
| Valkey | Caches, rate limits, the practice queue; nothing to keep |
| bge-m3 model volume | Downloaded again |
| `roboshop-ai` (Kafka, MongoDB, RabbitMQ volumes) | No workloads left |
| GitHub runners (`runners`, `runners-system`) | Idle; every job runs on GitHub-hosted runners |
| Databases `registry` (Harbor, removed), `shipping`, `app` | In the phase 4 archive only |
| pgAdmin data | Its server list comes from Git |
