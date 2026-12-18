# Ubuntu desktop on worker-4

A personal Ubuntu 24.04 engineering desktop (Xfce, Firefox, VS Code, Claude Code and the cluster tools) that you open
with an RDP client. It runs as one container on worker-4, the node labelled `moks.io/gui=true`
(docs/contabo-worker-4.md). worker-4 stays an ordinary k3s worker: the desktop is one pod with one volume, not a
desktop on the node. worker-3's desktop (docs/contabo-worker-desktop.md) is separate, and this chart does not touch it.

Jira: KAN-188, mainly KAN-191 (GUI worker isolation), KAN-194 (browsers, Claude Code, tools) and KAN-197 (monitoring
and administration). Follow-ups that are not in this chart yet are recorded there (see Limitations).

## Architecture

| Piece | Where |
| --- | --- |
| Helm chart (StatefulSet, Service, NetworkPolicy, PriorityClass) | `deploy/minikube/ubuntu-desktop` |
| Image, built, tested and scanned in CI, pushed to `ghcr.io/mrjithendar/ubuntu-desktop` | `deploy/minikube/ubuntu-desktop/image`, `.github/workflows/build-ubuntu-desktop-image.yml` |
| Image tests (FreeRDP under Xvfb) | `deploy/minikube/ubuntu-desktop/tests/image-test.sh` |
| Release, namespace, sizes, node, allow-list | `minikube-infrastructure/ubuntu-desktop.tf`, `var.ubuntu_desktop` in `minikube-infrastructure/vars/contabo-k3s.tfvars` |
| Who may connect directly | `"rdp"` in `contabo-k3s/ip-allow-list.json` (`"disabled"`: nobody), else GitHub secret `UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS` (environment `contabo-k3s`), else the IPv4 entries of the admin list (`"admin"` in the file, else `ADMIN_CIDRS`) |
| Password | Contabo secret, copied into Secret `ubuntu-desktop/ubuntu-desktop-password` by **Ubuntu Desktop - Management** |
| Operations | `.github/workflows/ubuntu-desktop-management.yml`, which runs `deploy/minikube/ubuntu-desktop/desktop-ctl.sh` |
| Alerts | group `ubuntu-desktop` in `deploy/minikube/observability/prometheus/files/alerts.yml` |

The chart is a `helm_release` in `minikube-infrastructure`, like the other cluster charts, not an Argo CD
Application: it needs a node label, a PriorityClass and a secret allow-list that Terraform checks at plan time, and it
is applied with the cluster by **Create Contabo k3s**. After the apply, that workflow runs `desktop-ctl.sh verify`: it
waits for the rollout and checks that RDP answers with TLS, so an apply is not reported as a working desktop when the
pod cannot start.

## Resources

The owner's numbers (`var.ubuntu_desktop` in `minikube-infrastructure/vars/contabo-k3s.tfvars`):

| | Value |
| --- | --- |
| CPU request / limit | 500m / 2000m |
| Memory request / limit | 1Gi / 4Gi |
| `/dev/shm` | 512Mi (memory-backed, counted against the 4Gi limit) |
| PriorityClass value | 0, `preemptionPolicy: Never` |
| Volume | 50Gi, `local-path` |
| Node | `worker-4` (`kubernetes.io/hostname`) and `moks.io/gui=true` |

With priority 0 and `preemptionPolicy: Never`, the desktop never evicts a production pod to start. If worker-4 has no
room, it stays Pending, and **Ubuntu Desktop - Management** (status) shows the scheduler's reason. There is no
dedicated taint yet, so other pods may still run on worker-4 (KAN-191).

## Installed software

From Ubuntu 24.04's signed archive unless noted. "Pinned" means a fixed version checked against a SHA-256 at build
time.

| Tool | Source |
| --- | --- |
| Xfce (terminal, Thunar, Mousepad, archive manager, screenshots, clipboard history) | Ubuntu |
| Firefox | Mozilla's apt repository, key checked by fingerprint |
| VS Code 1.151.0 | Microsoft's apt repository, key fingerprint `BC528686B50D79E339D3721CEB3E94ADBE1229CF` |
| Claude Code (latest, updates itself) | Not in the image: installed into the home at the pod's start with Anthropic's native installer, which checks the binary's SHA-256 against the release manifest (see Claude Code and Remote Control) |
| Node.js v26.15.0, npm | nodejs.org tarball, pinned SHA-256 |
| kubectl v1.37.2 (Kustomize as `kubectl kustomize`) | dl.k8s.io, pinned SHA-256 |
| Terraform 1.16.6 | releases.hashicorp.com, pinned SHA-256 |
| Helm v4.3.2 | get.helm.sh, checked against its published `.sha256sum` (not yet pinned in Git) |
| uv 0.13.17, yq 4.55.1 | copied from their ghcr.io images, pinned by digest |
| Git, gh, Python 3 with pip and venv, Go, Ansible, jq, vim, nano, tmux, htop, tree, zip, FFmpeg, Asciinema | Ubuntu |

Chromium is not in the image (Ubuntu ships it only as a snap, which a container cannot run). Google Chrome, the AWS
CLI v2 and the other tools below come from the install-tools action instead, with no image build.

## Tools (installed by the workflow, no image build)

**Ubuntu Desktop - Management** with action `install-tools` installs these on the running desktop, as root, without
ending sessions. They are listed in `deploy/minikube/ubuntu-desktop-tools/tools.conf`; change that file (or use the
`extra_packages` input for Ubuntu packages) and run the action again, rather than building a new image.

| Tool | Source and check |
| --- | --- |
| Google Chrome (stable), with a desktop shortcut | Google's apt repository; key fingerprint `EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796` checked, trusted for that repository only |
| AWS CLI v2 (latest) | awscli.amazonaws.com; the zip's PGP signature checked with the AWS CLI team's key (`aws-cli.asc`, fingerprint `FB5DB77FD5C118B80511ADA8A6310ACC4672475C`) |
| k9s, stern, eksctl (latest); Argo CD CLI v3.5.5 (the cluster's); istioctl 1.30.7 (the mesh's) | GitHub releases, checked against each release's published SHA-256 |
| make and build-essential, ShellCheck, ripgrep, fd, bat, fzf, direnv, httpie, git-lfs, rsync, socat, OpenSSH client, PostgreSQL, Redis and SQLite clients, dnsutils, netcat, ping, traceroute, whois, pipx, kubectx and kubens, man pages, emoji font | Ubuntu |

How they stay: a new pod starts from the image, so everything outside the volume is gone after a restart, a new image
or a Create Contabo k3s run. The action keeps its files on the volume in `/var/lib/desktop/tools` (the installer, the
package lists and every downloaded package and file). The chart's start hook (`tools.reinstallAtStart`) runs
`install-tools.sh --at-start` in the background at every pod start: it reinstalls the same versions from that cache,
with no internet needed, in under a minute. The pod log shows it as `Tools: ...` lines, and `tools-status` shows
what is installed. RDP works meanwhile; Chrome appears when the reinstall is done.

The hook only runs the installer when `/var/lib/desktop`, the tools folder and its files belong to root and nobody
else can change them, because the user's home is on the same volume. The action sets that each time.

**Chrome's sandbox:** Chrome's own sandbox needs user namespaces, which the pod's seccomp profile refuses. The launcher
(`/usr/local/bin/google-chrome`) then starts Chrome with `--no-sandbox`, and Chrome shows a warning bar about it. A
page that exploits a bug in Chrome is then confined only by the pod (the `desktop` user, no sudo, no cluster access).
Browse with that in mind. The launcher checks at every start, so Chrome gets its sandbox back by itself if the pod ever
allows user namespaces.

**Claude in Chrome:** open Chrome over RDP, add the Claude extension from the Chrome Web Store and sign in there. The
extension and its sign-in live in the Chrome profile in your home, on the volume, so they stay across pod starts.
Signing in is yours to do.

## Tool cache (KAN-255)

The desktop has its own package cache next to it: Deployment and Service `tool-cache` in namespace `ubuntu-desktop`,
pinned to the GUI node like the desktop (chart `deploy/minikube/ubuntu-desktop-tool-cache`, installed by Terraform from
`minikube-infrastructure/ubuntu-desktop-tool-cache.tf` with the cluster's infrastructure). It is the Lab tool cache that
ran in namespace `jithendar` (retired with the Lab pods), the same image and settings: tools by name and version, and
mirrors of PyPI, npm, the Terraform registries, Ubuntu's archives and the container registries, kept on a 10Gi
local-path volume on worker-4, with a second copy of every file in Cloudflare R2 once its keys are set.

- **Who reaches it:** only the desktop's pod, on port 8080 (`http://tool-cache.ubuntu-desktop.svc.cluster.local:8080`).
  Nothing in `jithendar` or outside the cluster. It is outside the mesh, and goes out only for DNS and to the internet
  on ports 80 and 443 (R2, the sites it mirrors), never to private ranges or the nodes' public addresses.
- **What uses it:** `install-tools.sh` (TOOL_CACHE_URL in `tools.conf`) sets the desktop up, at install-tools and at
  every pod start, with the internet as the fallback whenever the cache does not answer:
  - pip: `/etc/pip.conf`, the cache's index first and PyPI's as an extra index. The cache serves the packages of the
    Lab's Python sets; pip takes everything else from PyPI.
  - npm and npx: launchers that use the cache as the registry while its `/healthz` answers. A registry you set in the
    environment (`npm_config_registry`) wins; a project `.npmrc` registry does not, so set the variable for those.
  - apt: Ubuntu's archive and security sources go through APT's mirror list (`/etc/apt/mirrors/tool-cache-*.list`), the
    cache first and the archive next. Other repositories (Chrome, VS Code) are unchanged. When the cache does not answer
    while install-tools runs (or the desktop starts), APT goes to Ubuntu directly until the next run finds it answering,
    since APT retries a failing mirror for every file before moving on.
  - Terraform: `terraform init` first copies the registry providers it needs from the cache into
    `~/.cache/tool-cache/terraform`, and takes every other provider from its registry. A CLI config of your own
    (`TF_CLI_CONFIG_FILE`, `~/.terraformrc`) turns this off.
  - Container images: containerd (`/etc/containerd/certs.d/<registry>/hosts.toml`) and BuildKit
    (`/etc/buildkit/buildkitd.toml`) name the cache as the mirror of docker.io, ghcr.io, quay.io, gcr.io and
    registry.k8s.io. The desktop has no container runtime of its own; these are for one you add.
- **Operations:** "Ubuntu Desktop - Tool cache" (`ubuntu-desktop-tool-cache.yml`, `tool-cache-ctl.sh`): `status`,
  `r2-secret` (Secret `tool-cache-r2` from the `LAB_TOOL_CACHE_R2_*` secrets of environment `contabo-k3s`, never from
  Git; it then restarts the cache) and `verify`. "Ubuntu Desktop - Management" `tools-status` shows the desktop's side.

The cache starts on a fresh, empty volume on worker-4 and fills from the internet as tools are asked for; nothing is
copied from the old Lab cache (the owner deleted it and its volume in `jithendar` on 2026-12-18). In order (owner):
merge; run "Create Contabo k3s" with scope "infrastructure only" (cluster objects only, no node setup: worker-3 is not
touched); then "Ubuntu Desktop - Tool cache" `r2-secret` and `status`; "Ubuntu Desktop - Management" `install-tools`
and `tools-status`; "Ubuntu Desktop - Tool cache" `verify`; a desktop `restart` (confirm `yes`) and `tools-status`
again; check RDP and Remote Control.

## Security

- **Pod:** not privileged, `allowPrivilegeEscalation: false`, seccomp `RuntimeDefault`, no service account token, no
  host network, PID, IPC or paths. The container runs as root only so that xrdp's login service can check the password
  with PAM and start the session as `desktop` (uid 1000). It drops every capability and adds back only CHOWN,
  DAC_OVERRIDE, FOWNER, SETUID, SETGID, KILL and AUDIT_WRITE, all allowed by Pod Security `baseline`. Root cannot log
  in over RDP.
- **The desktop user:** not root, no sudo (the image fails to build if sudo is present), no kubeconfig and no
  Kubernetes token. It cannot read the password file.
- **Secrets:** nothing secret is in the image, the chart values or Git. The password is a Kubernetes Secret that the
  management workflow writes from Contabo's secrets management. You sign in to Claude Code, gh and cloud CLIs yourself,
  in the desktop, and those logins stay on the volume.
- **Sandboxes:** no browser or Electron sandbox is turned off. If VS Code cannot start its sandbox under the pod's
  restrictions, CI reports it rather than working around it (see Limitations).
- **Network:** outbound reaches DNS and the internet, not private ranges (pods, Services, the nodes' private network).
- **Untrusted code:** this desktop is personal. Generated or untrusted code runs in MOKS Lab Jobs, never here.

## Connecting

Only TLS is offered (TLS 1.2 or 1.3, no RDP standard security), with a certificate made on the pod's first start and
kept on its volume. Clients that require Network Level Authentication (CredSSP) are refused. With FreeRDP, use
`/sec:tls`. Windows App on macOS and iOS should connect with TLS, but that is not tested yet (see Tests).

- **Port-forward (the default, from anywhere with kubectl access):**
  `kubectl -n ubuntu-desktop port-forward pod/ubuntu-desktop-0 3389:3389`, then RDP to `localhost:3389`. User
  `desktop`, with the password from the Contabo secret.
- **Direct RDP at `rdp.jithendar.com:3389`:** the simple way is `contabo-k3s/ip-allow-list.json` (its `"rdp"` list,
  else the IPv4 entries of its `"admin"` list; see contabo-k3s/README.md, "IP allow-list file"): merge a change and
  **Update IP allow-list** applies it in about a minute. Without entries in the file, it is open to the IPv4 entries of
  `ADMIN_CIDRS` (the addresses allowed to
  the Kubernetes API, /16 or narrower), or, when it is set, to GitHub secret `UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS` in
  environment `contabo-k3s` instead: a JSON list of IPv4 addresses or networks, /16 or narrower (for example
  `["203.0.113.4", "198.51.100.0/24"]`, or comma separated). Run **Create Contabo k3s** with scope cluster and infrastructure (the DNS
  record and the firewall are in the cluster stage, the route in the infrastructure stage). Then point the RDP client
  at `rdp.jithendar.com` (port 3389, the default). The run's Check settings step says how many entries it used and
  from where. After that, a changed list needs only **Update IP allow-list** (about a minute). With none, the gateway has no listener, route or Service, and the client's session ends at once
  (Windows App: error 0x4). Example addresses (192.0.2.x, 198.51.100.x, 203.0.113.x) in the secret fail the run.
- **Taking access away:** remove the address from `"rdp"`, or write `"rdp": "disabled"` in
  `contabo-k3s/ip-allow-list.json` to turn direct RDP off for everyone, and merge. **Update IP allow-list** closes the
  gateway's port 3389 to those addresses, reads the policy back and checks it; it fails rather than leave old access
  in place, and an empty list with nothing configured is never taken as a revocation. See contabo-k3s/README.md,
  "Revoking RDP access".

Kept in the secrets, the allow-list stays out of Git, in Terraform's state and a Helm release Secret only. Put in
`contabo-k3s/ip-allow-list.json`, it is public, like the rest of this repository. The Terraform
variable is sensitive, so plans and logs show it as hidden, and Terraform's checks name the secret without printing its
entries.

The first time you connect, compare the certificate fingerprint your client shows with the one in the pod's log
(`kubectl -n ubuntu-desktop logs ubuntu-desktop-0 | grep 'RDP certificate'`).

### How a connection gets in, and why only the listed addresses do

1. `rdp.jithendar.com` is a DNS-only (grey cloud) A record for worker-4's public address, made by
   `contabo-k3s/terraform/cloudflare.tf` from Terraform's state (`cloudflare.rdp_hostname` in `nodes.auto.tfvars`):
   Cloudflare's proxy carries web traffic only, so `jithendar.com` itself cannot carry RDP.
2. ufw on the workers allows 3389 (`contabo-k3s/ansible/prepare.yml`), and HAProxy there (`edge.yml`) sends it to the
   Istio ingress gateway's NodePort 31390 with a PROXY protocol v2 header that carries the client's address, as it
   does for 80 and 443.
3. The gateway (port 3389, `deploy/minikube/istio/ingressgateway-nodeport.yaml`) reads that header, which it requires
   on this port, and its AuthorizationPolicy `ubuntu-desktop-rdp-allowlist` closes every connection whose client
   address is not in the allow-list (IPv4 only), before a byte reaches the desktop. TLS is xrdp's own, end to end.
4. The desktop's NetworkPolicy admits port 3389 only from the gateway's pods.

Test it from outside, which is the real proof: from an allowed address the RDP client gets a login screen; from
another address (a phone's mobile data) the connection is closed at once. If a blocked address gets a login screen,
delete the RDP Gateway at once (`kubectl -n istio-ingress delete gateway ubuntu-desktop-rdp`; port-forward keeps
working).

The gateway's NodePorts (31080, 31443 and 31390) answer on the nodes' private addresses only: k3s runs kube-proxy
with `nodeport-addresses=primary` (`contabo-k3s/terraform/inventory.tf`), so they are not open on the public addresses,
where ufw could not filter them and a client could send its own PROXY header with an address of its choosing. The
change takes effect at the next Create Contabo k3s run. To check it, from outside the cluster, a connection to a
worker's public address on 31390 must fail, while `rdp.jithendar.com:3389` still works from an allowed address.

## Persistence

One 50Gi `local-path` volume (PVC `data-ubuntu-desktop-0`) holds `/home` (files, browser profiles, VS Code, Claude
Code and Xfce settings) and the TLS certificate.

- The `local-path` class has `reclaimPolicy: Retain` (`deploy/minikube/storage/local-path.yaml`; k3s's own
  local-storage, which deletes, is disabled). **Ubuntu Desktop - Management** (status) shows the volume's actual
  reclaim policy and warns if it is not Retain.
- The StatefulSet keeps the claim when it is deleted or scaled to 0 (`persistentVolumeClaimRetentionPolicy` Retain).
- local-path does not enforce the 50Gi: the folder can grow until worker-4's disk is full. Status shows its use.
- `/var/lib/desktop/tools` holds the tools that install-tools installed and their cache (under 1Gi), so every pod
  start reinstalls them (Tools, above).
- The first start is idempotent: the home is made from `/etc/skel` only if it does not exist. Later starts never
  overwrite a file. They only make missing folders and copy the desktop shortcuts once, so a shortcut you delete stays
  deleted.

## Claude Code and Remote Control

Claude Code lives in the home, on the volume: `~/.local/bin/claude`, a link into `~/.local/share/claude/versions/`.
When it is missing, the pod's start (`image/desktop-start`) runs Anthropic's documented install command for Linux,
`curl -fsSL https://claude.ai/install.sh | bash`, as `desktop`, in the background: the desktop does not wait for it,
and a failed download never stops the pod (it tries three times, a minute apart, then again at the next start). Once
installed it stays across restarts and new images, and it updates itself there; nothing reinstalls it. The pod log
says which it did (`Claude Code: already in ...` or `Claude Code installed in ...`). `~/.local/bin` comes first on
`PATH` in the RDP session and in login shells. `claudeCode.install: false` in the chart's values stops the start from
installing it (a copy already in the home stays).

No key, token or account is in the image, the chart or Git: you sign in yourself, and the login stays in `~/.claude`
on the volume. Remote Control (using the desktop from Claude on your phone or the web; it needs a Pro, Max, Ultra,
Team or Enterprise plan and makes outbound HTTPS requests only) then starts by itself at every pod start.

### Remote Control, started by the pod

`claudeCode.remoteControl: true` (the default) makes the pod's start run `image/desktop-remote-control` as `desktop`,
in the background. Every 30 seconds it looks, and starts `claude remote-control` only when:

1. Claude Code is in the home (`~/.local/bin/claude`); until the install above finishes it waits;
2. you are signed in (`claude auth status`); signed out, it waits and starts nothing (it never signs in itself);
3. no `claude remote-control` of yours is running already, including one you started by hand, so the desktop is never
   listed twice.

It runs in `~/workspace`, inside a detached tmux session named `remote-control` (a terminal, as Remote Control
expects). When it ends it is started again after 30 seconds; when it keeps ending within 5 minutes of its start, the
wait doubles each time, up to 15 minutes. A restart, a new image or a node reboot starts it again with the pod. It
never stops the desktop: only xrdp does that.

Once, after the first pod with this feature starts:

1. Open a terminal in the desktop. If you have not signed in yet, run `claude`, then `/login`, sign in with your
   Claude account in the browser that opens (Firefox, in the desktop), and leave with `/exit`. Within 30 seconds
   Remote Control starts.
2. If Remote Control asks a one-time question (enable Remote Control, trust `~/workspace`), answer it once:
   `tmux attach -t remote-control`, answer, then detach with Ctrl+B then D. The answers stay in the home.
3. Stop starting it by hand: an old `tmux new -s rc` session is gone with the old pod, and a second one would list the
   desktop twice.

How to check it, from anywhere:

- **Claude on the phone or the web:** the desktop is listed under your computers (named after the pod,
  `ubuntu-desktop-0`, unless you renamed it).
- **Pod log** (`kubectl -n ubuntu-desktop logs ubuntu-desktop-0 | grep 'Remote Control:'`): one line per event,
  `started in /home/desktop/workspace`, `running`, `not signed in, so not started ...` or `ended after ...; starting it
  again in ...`. **Ubuntu Desktop - Management** (status) shows the last one.
- **In the desktop:** `tmux attach -t remote-control` shows Remote Control itself; `~/.local/state/remote-control/
  remote-control.log` keeps the same event lines and its screen output (kept under 5 MiB, one older copy as `.1`).

To stop it for a while, sign out (`claude auth logout`) or end it in its tmux session; signed in, it comes back within
30 seconds. To switch it off, set `claudeCode.remoteControl: false` in the chart's values and apply; you can then run
`claude remote-control` in a terminal yourself (start it inside `tmux` so it outlives the RDP client).

## Sending Lab evidence to a draft (KAN-252)

The desktop is the only Lab (moks-cms D-444). `moks-lab-evidence` (in the image, `/usr/local/bin`) sends one run done
here to a jithendar.com draft, for the draft's exact revision (moks-cms D-452). The draft's review page then shows it
as "For this revision", or "Stale" once the draft changes. It never edits, verifies or publishes anything.

1. In the CMS, Admin -> API keys: create a key with only `lab:evidence-submit` (admins only; the CMS refuses that scope
   beside any other). On the desktop, save it to `~/.config/moks-lab/evidence-key` and `chmod 600` it. The script
   reads the key from that file only, never from the command line or the environment.
2. `moks-lab-evidence ticket <draft id>` shows the draft's status and current revision.
3. `moks-lab-evidence submit <draft id> --title "..." --command "python3 -c 'print(42)'" [--capture terminal.png --checked] [--dry-run]`
   runs the commands you typed in an empty temporary folder (bash, 120 s each), then sends them with their output,
   exit codes and captures. Captures: PNG or GIF of the experiment's window or terminal only, looked at first
   (`--checked`); whole-desktop "Screenshot From ..." files are refused. The CMS refuses anything that looks like a
   credential and stores captures only with the MOKS-Labs watermark.

Only harmless, trusted experiments: the desktop holds your own logins. Clean-up: revoke the key in Admin -> API keys.
Rollback: `LAB_EVIDENCE_INGEST=off` in the CMS refuses every submission.

## Sessions

A disconnect leaves the session running, and the next login gets the same desktop back (xrdp `Policy=UB`,
`KillDisconnected=false`, no idle limit). One user, one session. Compositing is off, colour depth is 24 bits, and
sound, drives and printers are not redirected. The clipboard is on (`rdp.clipboard`).

## Operations: Ubuntu Desktop - Management

Run it from master (Actions, **Ubuntu Desktop - Management**). Actions that end open sessions need `confirm` set to
`yes`.

| Action | What it does |
| --- | --- |
| `status` | Replicas, password Secret, volume and its reclaim policy, pod state, node, image, restarts, the scheduler's reason when Pending, CPU and memory, disk use, open sessions, Remote Control's last log line, certificate expiry |
| `health-check` | Status, failing unless the pod is Ready and RDP selects TLS (and refuses a client without it) |
| `verify` | Waits for the rollout, then health-check (also run after every apply) |
| `start` / `stop` | Scale to 1 or 0. Stop keeps the volume, and a stopped desktop stays stopped across applies. Stop needs confirm |
| `restart` | A new pod on the same volume. Needs confirm |
| `set-password` | Writes the Contabo secret's password (making one if there is none) into the Secret. Run before the first start |
| `rotate-password` | A new password in the Contabo secret and the Secret, then a restart. Needs confirm |
| `install-tools` | Installs or updates Chrome and the other tools (Tools, above); `extra_packages` adds Ubuntu packages and is kept for later runs (`none` clears it). Sessions stay open |
| `tools-status` | What install-tools installed and cached, and the last pod start's reinstall |

An RDP check here means the RDP negotiation answered with TLS selected, not only that a TCP port is open.

## Upgrades and rollback

The image tag is a hash of `image/`, and the chart refuses to render without a digest. A change to `image/` goes
through a pull request, where CI builds, tests and scans it. On master, the build pushes the image and opens a pull
request that pins its digest. Merge it, then run **Create Contabo k3s** (infrastructure only), and `verify` checks the
new pod. To roll back, revert the digest pull request and apply again: the previous image is still in ghcr.io. The
volume stays the same both ways.

## Backup and restore

There is no automatic backup yet. An encrypted backup, with a restore tested into a separate volume, is a follow-up
under KAN-197. Until then, a manual copy to your own machine:

```
kubectl -n ubuntu-desktop exec ubuntu-desktop-0 -- tar -C / -czf - home var/lib/desktop > ubuntu-desktop-$(date +%F).tar.gz
```

Restore only with the desktop logged out, and only after keeping a copy of what is there now:

```
kubectl -n ubuntu-desktop exec -i ubuntu-desktop-0 -- tar -C / -xzf - < ubuntu-desktop-YYYY-MM-DD.tar.gz
kubectl -n ubuntu-desktop exec ubuntu-desktop-0 -- chown -R desktop:desktop /home/desktop
```

Then run **Ubuntu Desktop - Management** with `restart`.

## Monitoring

Through the cluster's Prometheus (cAdvisor): `UbuntuDesktopMemoryHigh` (over 90% of the memory limit for 10 minutes)
and `UbuntuDesktopOOMKilled` (a program killed at the limit). There is no kube-state-metrics, so a stopped or Pending
desktop raises no alert: status says why it is not running.

## Turning it on (owner, in this order)

1. Allow the build to open the digest pull request: Settings, Actions, General, "Allow GitHub Actions to create and
   approve pull requests".
2. Merge the desktop pull request. On master, **Build Ubuntu desktop image** pushes the image and opens a pull request
   that pins its digest.
3. Make the package public once: GitHub, your profile, Packages, `ubuntu-desktop`, Package settings, Change
   visibility. worker-4 pulls it without credentials, like the other `ghcr.io/mrjithendar` images.
4. Merge the digest pull request.
5. Optional, for RDP at `rdp.jithendar.com` from addresses other than the admin list: put them in `"rdp"` in
   `contabo-k3s/ip-allow-list.json`, or set secret `UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS` (above).
6. Run **Create Contabo k3s** with scope "infrastructure only". It makes namespace `ubuntu-desktop` and the release.
   The check after it reports "installed, not running" until step 7.
7. Run **Ubuntu Desktop - Management** with `set-password`, then with `verify`.
8. Connect, and compare the certificate fingerprint.

## Turning it off

Set `ubuntu_desktop = null` and apply infrastructure only. The namespace and release go. The volume and its folder on
worker-4 stay (Retain). Delete them by hand only when you no longer want the data: `kubectl get pv | grep
ubuntu-desktop`, `kubectl delete pv <name>`, then remove the folder under `/var/local-path-provisioner` on worker-4.

## Troubleshooting

- **Pending:** status shows the scheduler's message. Usually worker-4 is full, cordoned or down. The desktop never
  evicts other pods, and it cannot move to another node because its volume is on worker-4.
- **CreateContainerConfigError:** no password Secret. Run `set-password`.
- **Memory alerts:** close browser tabs or apps. At 4Gi the kernel kills the largest program, and unsaved work in it is
  lost.
- **RDP refused, or the session ends at once (Windows App error 0x4):** check that your address is in the allow-list
  (the infrastructure run's Check settings step prints how many entries it used), and use a TLS client (FreeRDP
  `/sec:tls`), or use port-forward.
- **A drain or a new image:** the pod gets SIGTERM. The session's programs get 10 seconds to save, then open sessions
  end. It starts again on worker-4.

## Tests

- `tests/test_ubuntu_desktop.py` checks the rendered chart (placement, retention, security context, allow-list, the
  owner's numbers) and the workflows.
- `minikube-infrastructure/tests/ubuntu-desktop.tftest.hcl` checks the Terraform values, and that the allow-list stays
  sensitive.
- `deploy/minikube/ubuntu-desktop/tests/image-test.sh` runs in CI on every image change, with a real RDP client: the
  limits, TLS only, a real Xfce login, a refused wrong password, Firefox rendering a page, VS Code starting, Claude
  Code installed into the home at first start and kept (not reinstalled) by a new container, Remote Control's loop
  running as the user and, with nobody signed in, starting nothing, the tools answering, reconnecting to the same session, files and the certificate surviving a new
  container, password rotation, and no password in the logs.
- `deploy/minikube/ubuntu-desktop-tools/tests/tools-test.sh` (workflow **Test Ubuntu desktop tools**) runs on every
  change to the tools, the chart or `desktop-ctl.sh`: install-tools on the pinned image with the chart's limits, every
  tool answering as the user, Chrome rendering a page headless, Chrome's repository being the only one it added, then a
  new container on the same volume getting every tool back from the cache through the chart's own start hook, and the
  hook refusing a folder that is not root's alone.
- Real devices (Windows App on macOS and iOS) are not tested. They are yours to try.

## Limitations

- Chrome runs without its own sandbox in the pod (Tools, above). Helm's checksum is fetched at build time, not pinned
  (KAN-194).
- VS Code may need its Chromium sandbox, which the pod's seccomp and no-new-privileges can block. CI reports this as a
  warning, and it is not worked around by turning the sandbox off (KAN-194).
- No automatic encrypted backup (KAN-197).
- No alert for a Pending or stopped desktop, which needs kube-state-metrics (KAN-197).
- No dedicated taint on worker-4 (KAN-191).
