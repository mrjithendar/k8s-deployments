# Worker 4: the Cloud VPS 6 that was linux-lab

Worker 4 is an ordinary k3s worker, managed by Terraform and Ansible like workers 1 to 3. It is the Cloud VPS 6 NVMe
(plan V166) that used to be the standalone linux-lab desktop. It carries one extra label, `moks.io/gui=true`, which
the Ubuntu desktop chart selects (a later pull request); nothing else is pinned to it.

Everything about it comes from the Contabo account and the Terraform state: no address, server name or password is
written in this repository.

## How it differs from workers 1 to 3

- **Label:** `node_labels` in [`contabo-k3s/terraform/nodes.auto.tfvars`](../contabo-k3s/terraform/nodes.auto.tfvars)
  gives `worker-4` the label `moks.io/gui=true`. Terraform passes it to k3s as `--node-label` in the agent's
  arguments (`inventory.tf`). k3s sets such labels only when the node first registers, so on a node already in the
  cluster a new label needs `kubectl label node <name> <key>=<value>` as well.
- **Name:** a new server gets the lowest free worker name that no server in the account carries, cancelled ones
  included. If the plan names it anything other than `worker-4`, the plan warns that `node_labels` names a node that
  is not there; rename the key in `nodes.auto.tfvars` to the name the plan shows before applying.
- **Firewall, network, flannel:** the same as the other workers. `prepare.yml` admits every node's public and private
  address on every node, and the private network and VXLAN apply to it like the others.
- **Web traffic:** like every worker, it runs HAProxy for the Istio gateway's NodePorts (`edge.yml`) and gets its own
  proxied A record in Cloudflare's round-robin DNS (`load_balancer = "dns"`). It therefore serves the web apps unless
  the owner decides otherwise (see the pull request).

## Joining it, in order

1. **Delete the stale node** left by the old hand-joined Lab worker, before any apply:
   `kubectl delete node linux-lab`. `drain-removed.yml` drains every worker that Terraform does not list.
2. **Contabo panel:** the server must be in region EU, on plan V166, running, with an **empty display name** (or its
   `vmiNNNNNNN` name). While its display name is `linux-lab` it stays out of the cluster.
3. **Plan:** run **Create Contabo k3s** with action `plan`, scope `cluster and infrastructure` and
   `allow_new_servers` ticked. In the summary, **Take over (reinstall)** must list `worker-4` only. Anything else
   listed there would be reinstalled too: stop and fix the display names first.
4. **Apply:** the same inputs with action `apply`. The server is **reinstalled** with Ubuntu 24.04 (everything on its
   disk is lost), named `jithendar-worker-4` in the panel, put in the private network and joined to k3s.

## Checks after the apply

```bash
kubectl get node worker-4 -L moks.io/gui            # Ready, label true
kubectl -n istio-system get pods -o wide --field-selector spec.nodeName=worker-4   # istio-cni-node Running
```

Pod to pod and DNS from a pod on worker-4 (a throwaway pod, removed when the shell exits; the image is the amd64
`nicolaka/netshoot` v0.17 from GHCR, pinned by digest):

```bash
kubectl run net-check --rm -it --restart=Never \
  --image=ghcr.io/nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a \
  --overrides='{"spec":{"nodeName":"worker-4"}}' -- bash
# inside it:
nslookup kubernetes.default.svc.cluster.local      # cluster DNS answers
ping -c3 <IP of a pod on another worker>           # from kubectl get pods -A -o wide
curl -sk https://kubernetes.default.svc/healthz    # a Service through kube-proxy (401/403 is fine, a timeout is not)
```

If a check fails, the k3s agent log on the node (`journalctl -u k3s-agent`) and the Ansible output of the apply say
why; nothing is retried by itself.

## Removing it again

Give it a display name that does not start with `jithendar-` and run the workflow with `allow_cancel`: it is drained,
then cancelled (see [`contabo-k3s/README.md`](../contabo-k3s/README.md)). Remove its entry from `node_labels` in the
same pull request.
