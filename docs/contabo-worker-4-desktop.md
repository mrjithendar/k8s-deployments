# Ubuntu desktop on worker-4

An Ubuntu 24.04 desktop (Xfce, Firefox) that you open with any RDP client. It runs as a container on worker-4, the
node labelled `moks.io/gui=true` (docs/contabo-worker-4.md). It is not a desktop on the node itself: worker-4 stays an
ordinary k3s worker, and the desktop is one pod with one volume.

| Piece | Where |
| --- | --- |
| Helm chart | `deploy/minikube/ubuntu-desktop` |
| Image (built in CI, pushed to `ghcr.io/mrjithendar/ubuntu-desktop`) | `deploy/minikube/ubuntu-desktop/image`, `.github/workflows/build-ubuntu-desktop-image.yml` |
| Release, namespace, allow-list parsing | `minikube-infrastructure/ubuntu-desktop.tf` (variable `ubuntu_desktop`) |
| Password | Contabo secret, copied into Secret `ubuntu-desktop/ubuntu-desktop-password` by `.github/workflows/ubuntu-desktop-password.yml` |
| Who may connect | `contabo-k3s/rdp-allowed-ips.txt` |

The chart is a `helm_release` in `minikube-infrastructure`, like the other cluster charts (binfmt, local-path,
Gatekeeper's constraints), and not an Argo CD Application. It belongs to the cluster rather than to an app: it needs
a node label, a PriorityClass and an allow-list that Terraform reads and checks at plan time, and it is applied with
the cluster by `create-contabo-k3s.yml`.

## Turning it on (owner, in this order)

1. Join worker-4 (docs/contabo-worker-4.md). `kubectl get nodes -l moks.io/gui=true` shows it.
2. Merge this pull request. On master, **Build Ubuntu desktop image** pushes the image and prints its digest in the
   run's summary.
3. Make the package public once: GitHub, your profile, Packages, `ubuntu-desktop`, Package settings, Change visibility.
   worker-4 pulls it without credentials, like the other `ghcr.io/mrjithendar` images.
4. Put that digest in `deploy/minikube/ubuntu-desktop/values.yaml` as `image.digest` (a one-line pull request). The
   chart refuses to render without it, so an image that was never built and tested here cannot run.
5. Choose the numbers and set `ubuntu_desktop` in `minikube-infrastructure/vars/contabo-k3s.tfvars` (the commented
   block there): CPU and memory requests and limits, the PriorityClass value and, if you want it, `shm_size`.
6. Run **Create Contabo k3s** with scope "infrastructure only". It makes namespace `ubuntu-desktop` and the release. The
   pod waits (`CreateContainerConfigError`) until step 7, and the apply does not wait for it.
7. Run **Ubuntu desktop password (contabo-k3s)** with `ensure`. It makes a password in Contabo's secrets management
   (Customer Control Panel, Secrets, name `ubuntu-desktop`, or the name in variable `UBUNTU_DESKTOP_PASSWORD_SECRET`)
   if there is none, and writes the Secret. The pod then starts.
8. Read the certificate's fingerprint: `kubectl -n ubuntu-desktop logs ubuntu-desktop-0 | grep 'RDP certificate'`. Your
   client shows the same fingerprint the first time it connects; accept it only if it matches.
9. Test the filter (below) from an allowed and a blocked address.

## Connecting

- **Directly** from an address in `contabo-k3s/rdp-allowed-ips.txt`: an RDP client to worker-4's public address, port
  31389. User `desktop`, the password from the Contabo secret. Only worker-4 answers on that port.
- **From anywhere else**, with kubectl access: `kubectl -n ubuntu-desktop port-forward pod/ubuntu-desktop-0 3389:3389`,
  then RDP to `localhost:3389`. This needs nothing in the allow-list.

Only TLS is offered (TLS 1.2 or 1.3; no RDP standard security), with the certificate made on the pod's first start
and kept on its volume. Clients that ask for Network Level Authentication (CredSSP) only are refused: Microsoft Remote
Desktop on macOS and Windows connect; with FreeRDP use `/sec:tls`.

To change who may connect, edit `contabo-k3s/rdp-allowed-ips.txt` (one IPv4 address or network per line, /16 or
narrower, written as its network address, at most 200 lines) and run **Create Contabo k3s**, infrastructure only. An
empty file closes direct RDP: the Service is removed and only port-forward works.

## Why only the listed addresses get in

worker-4's firewall (ufw) does not filter this port, and cannot: kube-proxy rewrites a NodePort connection to the
pod's address in the `nat` table before the packet reaches the `filter` table, and from there it is a forwarded
packet, not one for the node. ufw's rules are in INPUT; they never see it.

The filter is the chart's NetworkPolicy, enforced by k3s's own network policy controller (kube-router; k3s runs it
unless started with `--disable-network-policy`, which `contabo-k3s/terraform/inventory.tf` does not set). Its chain
`KUBE-ROUTER-FORWARD` is the first rule of the node's FORWARD chain. The policy admits port 3389 only from the
`ipBlock`s made from the allow-list. An `ipBlock` matches the packet's source address, so the source must still be the
client's: the Service has `externalTrafficPolicy: Local`, so kube-proxy does not masquerade it, and the other nodes,
which have no desktop pod, drop the port instead of forwarding it (forwarding would hide the client behind their own
address).

Check it yourself (read only), on worker-4:

```
iptables -S FORWARD | head -3                     # KUBE-ROUTER-FORWARD comes first
iptables -S | grep -i 'ubuntu-desktop'            # the policy's chain, with the allowed source networks
kubectl -n ubuntu-desktop get svc ubuntu-desktop -o jsonpath='{.spec.externalTrafficPolicy}'   # Local
```

And test it from outside, which is the real proof:

- From an allowed address: `nc -vz -w 5 <worker-4 address> 31389` connects, and the RDP client gets a login screen.
- From an address not in the list (a phone's mobile data, or a GitHub-hosted runner): the same command times out.
- From the allowed address, the same port on another worker also times out.

If the blocked address connects, delete the Service at once (`kubectl -n ubuntu-desktop delete svc ubuntu-desktop`;
port-forward keeps working) and tell me what `iptables -S FORWARD | head -3` shows.

## What the pod may do

Pod Security `baseline` (enforced on the namespace) and Gatekeeper's constraints: not privileged, no host network,
ports, PID or paths, no service account token. The container runs as root inside, because xrdp's login service
checks the password with PAM and starts the session as `desktop`. It drops every Linux capability and adds back only
CHOWN, DAC_OVERRIDE, FOWNER, SETUID, SETGID, KILL and AUDIT_WRITE (all allowed by `baseline`), with no privilege
escalation and seccomp `RuntimeDefault`. Root cannot log in over RDP. Outbound, it reaches DNS and the internet but
not private ranges (pods, Services, the nodes' private network).

## Drains, restarts and worker-4 going away

It is a StatefulSet with one replica and a node-pinned volume, so there are never two desktops on one volume.

- `kubectl drain worker-4`: the pod gets SIGTERM, open RDP sessions end (unsaved work in open apps is lost), and the
  pod stays Pending until worker-4 is uncordoned, because its volume is a folder on worker-4. Nothing else moves to
  make room: it cannot run on another node.
- A new image or a changed value: the same, then it starts again on worker-4.
- worker-4 deleted or rebuilt: the data on its disk is gone with it, unless you backed it up (below).
- The PriorityClass (its value is yours) decides what the scheduler may evict on worker-4 to start the desktop, and
  what may evict the desktop. Other pods here have priority 0.

## Storage, backup and restore

One 50Gi `local-path` volume (PVC `data-ubuntu-desktop-0`) holds `/home` and the TLS certificate. local-path does not
enforce the size: the folder can grow past 50Gi until worker-4's disk is full. The StorageClass keeps the volume
(`reclaimPolicy: Retain`): uninstalling the chart or deleting the PVC leaves the folder on worker-4.

Back up (a tar of the home and certificate, to your machine):

```
kubectl -n ubuntu-desktop exec ubuntu-desktop-0 -- tar -C / -czf - home var/lib/desktop > ubuntu-desktop-$(date +%F).tar.gz
```

Restore into a running pod (it replaces files with the same names; log out first):

```
kubectl -n ubuntu-desktop exec -i ubuntu-desktop-0 -- tar -C / -xzf - < ubuntu-desktop-YYYY-MM-DD.tar.gz
kubectl -n ubuntu-desktop exec ubuntu-desktop-0 -- chown -R desktop:desktop /home/desktop
kubectl -n ubuntu-desktop delete pod ubuntu-desktop-0
```

## Password

`ubuntu-desktop-password.yml` with `rotate` makes a new password in the Contabo secret, writes the Secret and restarts
the pod (open sessions end). The pod sets the password from the Secret every time it starts; it is never logged.

## Turning it off

Set `ubuntu_desktop = null` (or remove the block) and apply infrastructure only. The namespace and release go; the PV
and its folder on worker-4 stay (Retain). Delete them by hand when you no longer want the data:
`kubectl get pv | grep ubuntu-desktop`, then `kubectl delete pv <name>`, then remove the folder under
`/var/local-path-provisioner` on worker-4.
