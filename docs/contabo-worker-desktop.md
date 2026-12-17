# GNOME desktop on Contabo K3s worker 3 and the linux-lab VPS

A private Ubuntu GNOME desktop on worker 3, node name `worker-3` (`jithendar-worker-3` in the Contabo control panel,
which shows `<cluster>-<node name>`; Contabo Cloud VPS 6 NVMe: 6 vCPU, 12 GB, Ubuntu 24.04), which
stays a production k3s worker. The desktop is reached with RDP through an SSH tunnel; nothing new listens on the
internet and the firewall is not changed.

| Part | Path |
| --- | --- |
| Playbook (pins the host) | [`contabo-k3s/ansible/desktop.yml`](../contabo-k3s/ansible/desktop.yml) |
| Role | [`contabo-k3s/ansible/roles/linux_desktop`](../contabo-k3s/ansible/roles/linux_desktop/README.md) (design and task files) |
| Workflow | [`.github/workflows/contabo-worker-desktop.yml`](../.github/workflows/contabo-worker-desktop.yml), "Contabo K3s - Worker Desktop Management" |
| Login test | [`contabo-k3s/desktop-session-test.sh`](../contabo-k3s/desktop-session-test.sh) |

The same desktop can go on the linux-lab VPS, a standalone machine outside the cluster, with its own workflow:
see [The linux-lab VPS](#the-linux-lab-vps).

## Architecture

```
 Mac / iPhone (Windows App)                      worker-3
 ─────────────────────────                       ─────────────────────────────────────────────────────────
 RDP to localhost:13389 ──► ssh -L 13389:127.0.0.1:3389 ──► sshd :22 (key only, forward to 127.0.0.1:3389 only)
                                                               │
                                                               ▼
                                                  xrdp 127.0.0.1:3389 ─► xrdp-sesman ─► Xorg (xorgxrdp)
                                                                                         └► GNOME (Xorg session)
                                                  user-<uid>.slice: MemoryMax 5G, CPUQuota 200%
                                                  k3s-agent, containerd, pods: unchanged
```

- Only the workflow runs the playbook. It reads the cluster's Terraform state for the inventory (read only: no plan,
  no apply, no reconcile) and stops unless the inventory has `worker-3` as exactly one k3s agent that is
  not a server or the load balancer. The playbook checks the same again.
- It shares the queue `terraform-contabo-k3s` with the cluster workflow, so it never runs while the cluster is
  reconciled.
- No display manager runs (gdm3 is masked), the boot target stays `multi-user.target`, the node never suspends.
- The node's Kubernetes credentials, containerd's socket and the pods' volumes stay unreadable by the desktop user;
  `verify` checks that as that user.

## Secrets and variables

In the GitHub environment `contabo-k3s` (the one the cluster uses). The workflow also uses its existing
`SSH_PRIVATE_KEY` and `MK4_TERRAFORM_ROLE_ARN`.

| Name | Kind | Value |
| --- | --- | --- |
| `DESKTOP_PASSWORD_HASH` | Secret | The desktop password as a crypt(3) hash, never the password. On Ubuntu: `mkpasswd -m yescrypt` (package `whois`). On macOS: `openssl passwd -6`. Paste the line that starts with `$y$` or `$6$`. |
| `DESKTOP_SSH_PUBLIC_KEY` | Variable | The public half of a key on your Mac or iPhone, used only for the tunnel (for example `ssh-keygen -t ed25519 -f ~/.ssh/worker3-desktop`, then the `.pub` file). |

The password is set when the account is created and changed only by `rotate-password`; other runs leave it alone.
It is used for the RDP sign-in and unlocking the screen, never for SSH (the account has no SSH password login).

## Resources

| | Desktop and OS | Kubernetes pods |
| --- | --- | --- |
| Memory | about 5 GB: the desktop is capped at 5G (`MemoryMax`), throttled above 4G | about 7 GB |
| CPU | at most 2 cores (`CPUQuota=200%`), half the weight of pods under contention | the rest |

- The caps on the desktop apply with `install` and `configure` and need no restart.
- The node's allocatable is lowered by `apply-resource-reservations` only (kubelet `system-reserved=cpu=2,memory=5Gi`,
  through `/etc/rancher/k3s/config.yaml.d/50-linux-desktop.yaml`). Its report shows the allocatable before and after
  and the pods' requests against it; it stops if the requests would no longer fit.
- That action restarts k3s-agent. Running pods keep running, but for about a minute the node does not report status
  and nothing new is scheduled on it. Pick a quiet moment, such as a weekend evening, when no deployment is running.
  If the agent does not come back Ready, the role takes the reservation out and restarts it again.
- Preflight asks Prometheus for the last 7 days of the node's memory (`linux_desktop_history_window`). A
  point-in-time reading alone is not enough: if Prometheus does not answer, the report says so.

Thresholds (each a variable in `defaults/main.yml`): 5 GiB available memory, 25 GiB free on `/`, 10% free inodes,
no node pressure, a Ready node and a running agent, no other remote desktop or display manager.

## Install

1. Add the secret and variable above.
2. Merge the pull request. The workflow runs from `master` only.
3. Run the workflow with `action: preflight`. It changes nothing. Read the run's summary: node, Kubernetes,
   resources, the APT simulation (what would be installed, nothing removed, no protected package touched), and the
   blockers, if any.
4. Run `action: install` with `check_mode` unticked. It runs the preflight again and stops on any blocker, installs,
   then runs the health checks and a real RDP login with a throwaway user (deleted afterwards). (`install` in check
   mode stops after the preflight: the steps after the packages need the packages.)
5. Optional, in a quiet moment: `action: apply-resource-reservations` with `allow_k3s_agent_restart` ticked.

The packages come from Ubuntu's archive (about 700 on a minimal server, the preflight lists them) plus Firefox from
Mozilla's repository. Nothing already installed is upgraded.

## Workflow actions

Run from Actions → "Contabo K3s - Worker Desktop Management" → Run workflow. `target` has one choice.

| Action | Changes the node | Notes |
| --- | --- | --- |
| `preflight` | No | The default. |
| `install` | Yes | Preflight first; stops on blockers. `install_developer_tools` adds VS Code, Terraform, Node.js, kubectl, Helm and AWS CLI. |
| `configure` | Yes | Re-applies settings (users, xrdp, session, limits, SSH tunnel rule); installs no desktop packages. |
| `status` | No | Services, sessions, limits, listeners. |
| `verify` | No | The health checks and the login test. |
| `restart-rdp` | Yes | Restarts xrdp; connected clients drop and can reconnect. |
| `apply-resource-reservations` | Yes | Needs `allow_k3s_agent_restart`. See Resources. |
| `rotate-password` | Yes | Sets the password from `DESKTOP_PASSWORD_HASH`. |
| `uninstall` | Yes | Needs `confirm_uninstall` set to `uninstall worker-3`. See Rollback. |

`check_mode` (ticked by default) runs any action with `--check --diff`: nothing changes. Untick it to act. The
summary of every run holds the reports; node addresses are masked because the repository's logs are public.

## Connect from a Mac

1. Start the tunnel (the key only allows this forward; there is no shell, so `-N` is required):

   ```bash
   ssh -N -i ~/.ssh/worker3-desktop -L 13389:127.0.0.1:3389 jithendar@<worker-3 public address>
   ```

   The address is in the Contabo control panel. Leave the command running. To keep it in `~/.ssh/config`:

   ```
   Host worker3-desktop
     HostName <worker-3 public address>
     User jithendar
     IdentityFile ~/.ssh/worker3-desktop
     IdentitiesOnly yes
     LocalForward 13389 127.0.0.1:3389
     ServerAliveInterval 30
     SessionType none
   ```

   then `ssh worker3-desktop`.
2. In Windows App: Add PC, PC name `localhost:13389`, user account `jithendar` with the desktop password. In the
   PC's display settings, turn on dynamic resolution and leave "use all monitors" off. Clipboard is on.
3. Close the window to disconnect: GNOME keeps running. Connect again to get the same session back. A disconnected
   session ends after 24 hours (`linux_desktop_disconnected_timeout`).

The first sign-in may show a certificate warning: xrdp uses the node's own self-signed certificate. Check the
fingerprint once and accept it.

## Connect from an iPhone or iPad

Windows App for iOS cannot open an SSH tunnel itself, so a second app holds it:

1. An SSH app with port forwarding (for example Termius): a host with the worker's address, user `jithendar` and the
   private key (generate it in the app and put its public key in `DESKTOP_SSH_PUBLIC_KEY`, then run `configure`).
   Add a local port forward: local port 13389 → `127.0.0.1:3389`. Start it.
2. In Windows App, add a PC `localhost:13389` with user `jithendar`.
3. iOS suspends apps in the background after a while; if Windows App loses the connection, open the SSH app to
   restart the forward, then reconnect. The GNOME session is still there.

This path was not tested on a phone before the first install.

## Private RDP (no tunnel)

Only for a private network both ends are on (for example the Contabo private network, or a VPN you run yourself;
the role sets up no VPN). Change these in the role's `defaults/main.yml` through a pull request, then run
`configure`:

```
linux_desktop_rdp_bind_address: <a private address of worker 3>
linux_desktop_allow_private_bind: true
```

The role refuses public addresses and addresses that are not on the node. On the Contabo private network every node
and every pod can reach that address (`prepare.yml` lets them in), so the RDP password is then the only gate. Port
3389 is never opened in the firewall by this role; 3390 and VNC are never used. The tunnel is the safer choice.

Apache Guacamole can use the same xrdp later: it is a normal RDP server with TLS and clipboard on.

## Service management

On the node, as root:

```bash
systemctl status xrdp xrdp-sesman          # the RDP services
ss -ltnp | grep -E ':3389|:3350'           # 127.0.0.1 only
loginctl list-sessions                     # desktop sessions
systemctl status user-$(id -u jithendar).slice   # the limits and what the desktop uses
loginctl terminate-user jithendar          # end the desktop session (files kept)
```

Use the workflow for anything else, so the role's record stays right.

## Troubleshooting

| Symptom | Look at |
| --- | --- |
| Windows App: can't connect | Is the tunnel running? `nc -z localhost 13389` on the Mac. On the node: `systemctl status xrdp`, `ss -ltn` shows `127.0.0.1:3389`. |
| Sign-in fails | `journalctl -u xrdp-sesman -n 100` and `/var/log/xrdp-sesman.log`. The user must be in `rdp-users`; the password is the one from the last `rotate-password` or the first install. |
| Black screen or the session closes at once | `~jithendar/.xsession-errors` and `~jithendar/.xorgxrdp.*.log`. Another session of the same user signed in at the console or on SSH with a display can block GNOME; `loginctl terminate-user jithendar` and retry. |
| "Security layer" or TLS error | xrdp must read `/etc/ssl/private/ssl-cert-snakeoil.key`: `id xrdp` must show `ssl-cert`. Run `configure`. |
| Slow or frozen desktop | The `status` report's rows "Desktop held back by its limits" and "Desktop rendering" say whether its CPU or memory cap is holding it back. A VPS has no GPU, so GNOME always draws with the CPU (llvmpipe): the role keeps GNOME light (no animations, solid background, no desktop icons). From far away, the Windows App over the SSH tunnel is smoother than the browser. On a k3s worker, pods are not affected. |
| Network changed after a reboot | Should not happen: the role diverts `/lib/netplan/00-network-manager-all.yaml` (see the role README). `dpkg-divert --list | grep netplan` shows the diversion while the desktop is installed; `verify` checks the renderer. |
| Run stops at "Check the inputs" | `check_mode` off for `uninstall` or `apply-resource-reservations` needs the confirmation or the restart flag. |

## Rotating the password

On linux-lab, change the password in Contabo first, then run `rotate-password` with `check_mode` unticked (see
[The linux-lab passwords](#the-linux-lab-passwords)). On the worker desktop:

1. Make a new hash and replace `DESKTOP_PASSWORD_HASH`.
2. Run `rotate-password` with `check_mode` unticked.
3. GNOME's keyring (saved passwords, Wi-Fi is not used) is still locked with the old password. At the next sign-in
   GNOME asks for the old one; or open "Passwords and Keys" and change the "Login" keyring's password.

The hash never appears in logs (`no_log`), and only the actions that need it receive the secret.

## Rollback and uninstall

Run `uninstall` with `confirm_uninstall` = `uninstall worker-3` (dry run first with `check_mode`). If the
kubelet reservation is in place, also tick `allow_k3s_agent_restart`; without it the uninstall stops and changes
nothing.

It:

- purges only the packages the role's record says it installed (packages that were on the node before stay), with
  an APT simulation first; never a plain `apt autoremove`;
- removes the files, SSH rule, repositories and diversions it added, restores xrdp's settings from the first backup
  where xrdp was there before, unmasks the units it masked and puts the boot target back;
- removes the kubelet reservation (restarting k3s-agent) if allowed;
- keeps `/home/jithendar` and locks the account; keeps `/var/backups/linux-desktop`;
- leaves the node's cordon state as it found it and never drains;
- then runs the health checks: SSH, k3s, network, firewall.

## MOKS Lab

`linux_desktop_moks_lab_enabled: false` (the default) creates nothing; if a `moks-lab` account already exists it is
locked. Set it true to create a locked `moks-lab` account (no password, no shell, no privileged groups), ready for future
MOKS Lab automation. It gets no Kubernetes access.

## Observability

Nothing is added to the monitoring stack. Suggestions, using the Prometheus and Grafana already in the cluster:

- A Grafana panel of
  `container_memory_working_set_bytes{job="kubernetes-cadvisor",node="worker-3",id=~"/user.slice/user-.*"}`
  (the series the preflight reads, for the desktop's slice) next to the pods' memory on the node, to see how close
  the desktop runs to its 5G cap.
- An alert when the node reports MemoryPressure (for example `kube_node_status_condition` where kube-state-metrics
  runs).
- An alert on the node's available memory below 1 GiB for 10 minutes.
- Watching the node's allocatable after `apply-resource-reservations`, so new deployments that no longer fit are
  noticed.

## The linux-lab VPS

linux-lab is a Contabo Cloud VPS 6 of its own (Ubuntu 24.04), outside the k3s cluster. It gets the same desktop from
the same role, with everything about Kubernetes left out (`linux_desktop_kubernetes_node: false`): no Kubernetes API,
no pods, no kubelet reservation, no k3s-agent checks. The preflight stops if k3s runs on it after all.

| Part | Path |
| --- | --- |
| Playbook (pins the host) | [`contabo-k3s/ansible/linux-lab.yml`](../contabo-k3s/ansible/linux-lab.yml) |
| Inventory (no address in it) | [`contabo-k3s/ansible/inventory/linux-lab.yml`](../contabo-k3s/ansible/inventory/linux-lab.yml) |
| Workflow | [`.github/workflows/linux-lab-desktop.yml`](../.github/workflows/linux-lab-desktop.yml), "Linux Lab - Desktop Management" |

The workflow has no Terraform and no cluster state, and its own queue (`linux-lab-desktop`), so it never waits for or
blocks the cluster's workflows. Its only AWS use is reading the lab proxy's Terraform state (one object, read only)
for `install` and `configure`: see [The lab proxy](#the-lab-proxy). Its actions are those of the worker workflow except
`apply-resource-reservations`; `uninstall` needs `confirm_uninstall` set to `uninstall linux-lab`. The desktop's limits
are larger on a machine of its own: `MemoryHigh` 8G, `MemoryMax` 10G, `CPUQuota` 500% (set in `linux-lab.yml`).

**Keep it out of the cluster.** The cluster's Terraform adopts every EU server on the workers' plan whose display
name in the Contabo control panel is empty, its `vmi…` name, or starts with `jithendar-`, and reinstalls it as a
worker on the next cluster run. Give linux-lab a display name that does not start with `jithendar-`, such as
`linux-lab`, before any cluster workflow runs.

### Setting it up

linux-lab has an SSH key of its own for the workflow, not the cluster's key, and runs from the same GitHub
environment, `contabo-k3s`, as the worker desktop; it uses only SSH and its own secrets from it.

**Its name is `linux-lab.jithendar.com`**, for SSH: the workflow, your Mac's RDP tunnel and moks-cms all connect to
it. In Cloudflare DNS it is an `A` record to the VPS's public IPv4 address with the proxy off (grey cloud, "DNS
only"): Cloudflare's proxy carries web traffic only, so an orange-cloud record would break SSH. The browser desktop
has a name of its own, `lab-desktop.jithendar.com` (see [Browser access](#browser-access-lab-desktopjithendarcom)).

1. On your Mac, make the key and put it on the VPS. `ssh-copy-id` asks for the root password once, in your own
   terminal:

   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/linux-lab-ansible -N "" -C linux-lab-ansible
   ssh-copy-id -i ~/.ssh/linux-lab-ansible.pub root@linux-lab.jithendar.com
   ssh -i ~/.ssh/linux-lab-ansible root@linux-lab.jithendar.com true && echo key works
   ```

   Once the key works, you can turn off password logins for SSH on the VPS (`PasswordAuthentication no` in a file
   under `/etc/ssh/sshd_config.d/`, then `systemctl reload ssh`). The role does not change this.
2. In GitHub, Settings > Environments > `contabo-k3s`, add:

   | Name | Kind | Value |
   | --- | --- | --- |
   | `LINUX_LAB_HOST` | Secret | `linux-lab.jithendar.com` (or the VPS's public IPv4 address). A secret, so GitHub masks it in the public logs. moks-cms connects to the same value. |
   | `LINUX_LAB_SSH_PRIVATE_KEY` | Secret | The whole of `~/.ssh/linux-lab-ansible` (the private key, from `-----BEGIN` to `-----END`). |
   | `LINUX_LAB_SSH_HOST_KEY` | Variable (optional) | linux-lab's SSH host key as `type key`, no address: the output of `cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub` on the VPS (run it in your own SSH session). Set, both linux-lab workflows refuse a host that shows another key; not set, the first key seen is trusted and the run prints a warning. |

   `DESKTOP_SSH_PUBLIC_KEY` is the worker desktop's (see [Secrets and variables](#secrets-and-variables)); add it
   there too if it is not set yet. The passwords are Contabo secrets: see
   [The linux-lab passwords](#the-linux-lab-passwords).

3. Run "Linux Lab - Desktop Management" with `preflight` (read only), then `install` with check mode off.

### The linux-lab passwords

You keep both passwords in Contabo: Customer Control Panel > Secrets, type password. The workflow only reads them; it
never makes or changes one (except jithendar's first password on a brand-new machine, below).

| Contabo secret | User | What it opens |
| --- | --- | --- |
| `linux-lab-desktop` | `jithendar` | RDP, the screen lock, `sudo`, and the browser login (one sign-in in the browser also opens the desktop) |
| `linux-lab-ubuntu` | `ubuntu` | The machine's own administrator (Contabo's image user, password-less `sudo` from cloud-init) |

Other names: set the repository variables `LINUX_LAB_DESKTOP_PASSWORD_SECRET` and `LINUX_LAB_UBUNTU_PASSWORD_SECRET`.

- `rotate-password` (check mode off) applies both, as they are in Contabo now: jithendar's (and the browser login's,
  if browser access is installed) and ubuntu's. It stops before any change if either secret is missing. To change a
  password, change it in Contabo, then run `rotate-password`.
- `install`, `configure` and `web-install` read `linux-lab-desktop`; until it exists they fall back to the old
  `DESKTOP_PASSWORD_HASH` and `DESKTOP_WEB_PASSWORD_SHA256` secrets, which can be deleted from GitHub once it does. A
  first `install` on a fresh VPS with neither creates `linux-lab-desktop` with a new 24-character password.
- **The passwords stay after a reboot.** Contabo's cloud-init sees a new instance id after some reboots and runs its
  per-instance modules again, which reset ubuntu's password. The role leaves `set_passwords` out of cloud-init
  (`/etc/cloud/cloud.cfg.d/99-linux-desktop-passwords.cfg`), so only `rotate-password` sets them.
- **jithendar is an administrator** (`linux_desktop_user_admin` in `linux-lab.yml`): in `sudo`, `adm` and `docker`, with
  `/etc/sudoers.d/linux-desktop-admin` (`ALL=(ALL:ALL) ALL`, checked by `visudo` before it is written). `sudo` asks for
  jithendar's own password; `linux_desktop_user_sudo_nopasswd: true` drops that. The desktop password is now a root
  password: keep it long, and keep the RDP allow-list tight. "Software Updater" and package installs in the desktop ask
  for jithendar's password, not ubuntu's.

The workflow uses the Contabo API secrets of the `contabo-k3s` environment (`CONTABO_CLIENT_ID`,
`CONTABO_CLIENT_SECRET`, `CONTABO_API_USER`, `CONTABO_API_PASSWORD`) for this. A password exists on the runner only in
a private temporary file, is masked in the log and deleted before Ansible starts; Ansible gets only its hashes
(`no_log`). It is never in Git, the log or an artifact.

### Faster RDP (xrdp 0.10 with H.264)

Ubuntu 24.04 ships xrdp 0.9.24, which sends the screen as bitmaps. On linux-lab (`linux_desktop_xrdp_source` in
`linux-lab.yml`) the role builds xrdp 0.10.7 and xorgxrdp 0.10.5 from the upstream release tarballs instead (pinned
SHA-256 in the role's defaults; the "xrdp build check" workflow also verifies their signatures and builds them on every
change), with H.264 for the graphics pipeline. Windows App uses it on its own. The build installs under `/usr/local`,
lists its files in the role's state directory, and replaces the `xrdp` and `xorgxrdp` packages; `uninstall` removes it.
xrdp 0.10 runs as the `xrdp` user, not root.

**It waits while someone is signed in**: `configure` skips the upgrade (the run says so) while an RDP session is open,
because it would end it. Sign out of the desktop first, or tick `end_desktop_sessions` (unsaved work is lost).

The role also:

- Overrides the xrdp units so that restarting xrdp no longer restarts `xrdp-sesman` (Ubuntu's `BindsTo=`): a restart
  used to make sesman forget the running session, and the next login started a second GNOME that failed with
  "Session manager already running".
- Turns on BBR congestion control and `fq`, and keeps TCP from slowing down after idle (`linux_desktop_network_tuning`):
  better on a long, lossy path such as a Mac far from the VPS.
- Hides the update notifier and Evolution's alarm notifier in the desktop session, and stops the cursor blinking.

In Windows App, edit the PC: Display > untick "Optimize for Retina displays", and pick a resolution no larger than you
need; the fewer pixels, the faster.

### The lab proxy

linux-lab's websites (the browser and anything that reads the GNOME proxy setting or `http_proxy`) go through the lab
US proxy (`lab-us-proxy/`, Squid on Oracle Cloud), like the lab sandbox's browser (`linux_desktop_proxy` in
`linux-lab.yml`). The workflow reads the proxy's address, user and password from its Terraform state for `install` and
`configure`; the machine runs a Squid of its own on `127.0.0.1:3128` that passes everything on to it with the password,
so the desktop's settings hold no password. Local addresses (`localhost`, private ranges, `*.local`, `*.svc`) go
direct. The `status` report's row "Websites through the lab proxy" shows the country websites see.

Order, once: run "Lab US proxy (Oracle Cloud)" `apply` (its firewall then lets in linux-lab's address, from
`LINUX_LAB_HOST`), then `configure` here. Run the proxy's `apply` again whenever linux-lab's address changes. Without
the proxy's state, `configure` leaves the forwarder as it is and says so.

To connect from your Mac, start the tunnel with the desktop key (the one in `DESKTOP_SSH_PUBLIC_KEY`) and leave it
running; it only allows this one forward, so `-N` is required:

```bash
ssh -N -i ~/.ssh/linux-lab-desktop -L 13389:127.0.0.1:3389 jithendar@linux-lab.jithendar.com
```

Write `127.0.0.1`, not `localhost`: the key allows the forward to `127.0.0.1:3389` only. Or keep it in `~/.ssh/config`
and run `ssh linux-lab-desktop`:

```
Host linux-lab-desktop
  HostName linux-lab.jithendar.com
  User jithendar
  IdentityFile ~/.ssh/linux-lab-desktop
  IdentitiesOnly yes
  LocalForward 13389 127.0.0.1:3389
  ExitOnForwardFailure yes
  ServerAliveInterval 30
  SessionType none
```

Then in Windows App add the PC `localhost:13389`, as in [Connect from a Mac](#connect-from-a-mac).

### Browser access (lab-desktop.jithendar.com)

The desktop can also be opened in a browser, at `https://lab-desktop.jithendar.com`, with nothing to install on the Mac.
Role [`linux_lab_web`](../contabo-k3s/ansible/roles/linux_lab_web/README.md), playbook
[`linux-lab-web.yml`](../contabo-k3s/ansible/linux-lab-web.yml), workflow actions `web-install`, `web-status` and
`web-remove`.

```
browser ──HTTPS──> Cloudflare Access (your email) ──> Cloudflare Tunnel "linux-lab"
                                                        │ (cloudflared dials out from the VPS)
                                                        v
     linux-lab: Guacamole 127.0.0.1:8080 ──> guacd 127.0.0.1:4822 ──> xrdp 127.0.0.1:3389 ──> GNOME
```

Nothing new listens on the VPS's public address: Guacamole, guacd and cloudflared's metrics are bound to 127.0.0.1,
cloudflared only dials out (over TCP), and RDP stays on loopback as before. The health checks fail the run if a new
port opens to the network. Cloudflare Access is the gate in front: a browser that has not signed in to Access never
reaches the Guacamole login. That is why `lab-desktop.jithendar.com` is the tunnel's CNAME, which Cloudflare makes, and
not an A record to the VPS's address: an A record would send the browser to the VPS itself, where nothing listens,
and opening a port for it would put a desktop login on the internet. It is a different name from
`linux-lab.jithendar.com`, the grey-cloud A record that SSH uses, because one DNS name can be only one of the two. It
is one level under `jithendar.com`, so Cloudflare's free certificate covers it (a name like `x.linux-lab.jithendar.com`
would need a paid one). The cluster's Terraform does not manage either name.

One-time setup, in the Cloudflare dashboard and GitHub (only the account owner can do these):

1. **Access first**, so the name is never open: Zero Trust > Access > Applications > Add an application >
   Self-hosted. Name `lab-desktop`, domain `lab-desktop.jithendar.com`, a policy that allows only your own email.
2. **Tunnel**: Zero Trust > Networks > Tunnels > Create a tunnel > Cloudflared, name `linux-lab`. Copy the token, the
   long text after `--token` in the install command it shows; do not run that command on the VPS, the role runs
   cloudflared. Save it as the secret `LINUX_LAB_TUNNEL_TOKEN` of environment `contabo-k3s`:

   ```bash
   gh secret set LINUX_LAB_TUNNEL_TOKEN --env contabo-k3s --repo mrjithendar/k8s-deployments
   ```

   (`gh` asks for the value; paste it there, not into a chat or a file.)
3. **Public hostname** in that tunnel: subdomain `lab-desktop`, domain `jithendar.com`, service `HTTP`, URL
   `127.0.0.1:8080`. Write `127.0.0.1`, not `localhost`: Guacamole listens on 127.0.0.1 only, and cloudflared can
   read `localhost` as `::1`, which gives a 502 Bad Gateway after the Access sign-in. Cloudflare creates the DNS
   record. Leave the `linux-lab` A record as it is: it is SSH's.
4. **Browser password**: the Guacamole login is user `jithendar` and the desktop password, from the Contabo secret
   `linux-lab-desktop` (see [The linux-lab passwords](#the-linux-lab-passwords)); one sign-in opens the desktop too
   (Guacamole passes it on to xrdp). Run `rotate-password` once first if that secret does not exist yet.

5. Run "Linux Lab - Desktop Management" with `web-install`, check mode on, then again with check mode off. The run
   installs Docker (`docker.io`, `docker-compose-v2`, recorded for removal), pulls the pinned images and starts them,
   then checks: no new port on the network, everything on loopback, Guacamole answers, the tunnel is connected.

Then open `https://lab-desktop.jithendar.com`: Cloudflare asks for your email and a code, then Guacamole asks for
`jithendar` and the password, and the desktop opens in the tab. `web-status` reruns the checks read only;
`web-remove` (with `confirm_uninstall` set to `web-remove linux-lab`) stops the containers and purges only what
`web-install` installed. The tunnel, the Access app and the DNS record stay in Cloudflare until you delete them. To
change the password, run `rotate-password`.

The browser connection is set up for a long link: 16-bit colour, no sound and none of the visual extras (wallpaper,
font smoothing, window contents while dragging). Each screen change still goes through Cloudflare to the VPS and
back, so from Asia to an EU VPS the Windows App over the SSH tunnel (see [Connect from a Mac](#connect-from-a-mac))
feels faster. `linux_lab_web_rdp_color_depth: 24` gives better colours on a fast link.

### Direct RDP from your own addresses (no tunnel)

Windows App can connect straight to `linux-lab.jithendar.com` (port 3389), with no SSH tunnel, from the addresses you
list and from nowhere else:

```
Windows App ──TCP 3389──> linux-lab public IPv4: nftables table "linux_lab_rdp" (your addresses only, all else dropped)
                          └─ systemd socket (linux-lab-rdp.socket) ──> xrdp 127.0.0.1:3389 ──> GNOME
```

xrdp itself stays on loopback, so the SSH tunnel and the browser keep working as before, from anywhere. The firewall
table is the machine's only rule on port 3389, loaded by its own unit (`linux-lab-rdp-firewall.service`) early at
boot; the socket is bound to that unit and never listens without it. ufw and every other rule are left alone. xrdp on
linux-lab accepts TLS only (`security_layer=tls`).

The list is the file [`linux-lab/rdp-allowed-ips.txt`](../linux-lab/rdp-allowed-ips.txt) in this repository. No
variable or secret holds it. **This repository is public, so every address in that file is public.**

1. Find your public IPv4 address on the machine you connect from (on your Wi-Fi, not a VPN):

   ```bash
   curl -4 ifconfig.me
   ```

2. Add it to `linux-lab/rdp-allowed-ips.txt` on master, one per line, with a comment after `#` if you like:
   `203.0.113.7  # Mac at home`. A network works too (`198.51.100.0/24`), at most a /16 and at most 200 entries;
   IPv6 is refused (RDP listens on IPv4 only). Editing the file on github.com and committing to master is enough.
3. The workflow "Linux Lab - RDP allow-list" starts by itself for that commit and applies the list on linux-lab. It
   checks the list (nothing changes if an entry is wrong), loads the allow-list, opens the socket, then checks: xrdp
   still on loopback, one public socket, the allow-list in force, the GitHub runner (not on the list) turned away, no
   other new port. A change to that file builds no image and runs no other workflow. To apply it again by hand (after
   a restart, say), open the workflow and press Run workflow; `rdp-allow` in "Linux Lab - Desktop Management" does the
   same.
4. In Windows App: Add PC, PC name `linux-lab.jithendar.com`, user account `jithendar` with the desktop password.
   Accept the self-signed certificate once.

**When your address changes, RDP stops answering.** Home connections get a new address from time to time, and
travel (another country, a hotel, a phone hotspot) always gives a different one. Then run `curl -4 ifconfig.me` again
and add the new address to the file (drop the ones you no longer use). Until it is applied, the browser at
`lab-desktop.jithendar.com` and the SSH tunnel work from anywhere.

To close direct RDP again, remove every address from the file: the socket, the units and the table go, and port 3389
is closed to the network as before. Do that before `uninstall`.

### moks-cms lab tests on linux-lab

linux-lab is also where moks-cms runs lab tests, beside the desktop. moks-cms logs in over SSH as `moks-lab`, its own
account (not root, not `jithendar`, password locked, no privileged groups). Role
[`moks_lab`](../contabo-k3s/ansible/roles/moks_lab/README.md), playbook
[`linux-lab-moks.yml`](../contabo-k3s/ansible/linux-lab-moks.yml), workflow actions `moks-lab-install`,
`moks-lab-status` and `moks-lab-remove` (needs `confirm_uninstall` = `moks-lab-remove linux-lab`).

Its one key can only run tests by name: `list` shows them, `run <name> [arg ...]` runs one and returns its output and
exit code. No shell, no terminal, no port forwarding, and it works only from the addresses in `MOKS_LAB_ALLOWED_FROM`
(the k3s nodes; pods leave the cluster with their node's address). SSH itself stays open as before, so the workflow and
your own tunnel keep working; the desktop user, RDP and browser access are not changed.

Setup, once:

1. Make the key on your Mac:
   `ssh-keygen -t ed25519 -N "" -C moks-lab -f ~/.ssh/moks-lab`
2. In GitHub, environment `contabo-k3s`: variable `MOKS_LAB_SSH_PUBLIC_KEY` = the contents of `~/.ssh/moks-lab.pub`;
   secret `MOKS_LAB_ALLOWED_FROM` = the k3s nodes' public IPv4 addresses, comma separated (from the Contabo panel);
   secret `MOKS_LAB_SSH_PRIVATE_KEY` = the whole of `~/.ssh/moks-lab`:

   ```bash
   gh variable set MOKS_LAB_SSH_PUBLIC_KEY --env contabo-k3s --repo mrjithendar/k8s-deployments < ~/.ssh/moks-lab.pub
   gh secret set MOKS_LAB_ALLOWED_FROM --env contabo-k3s --repo mrjithendar/k8s-deployments
   gh secret set MOKS_LAB_SSH_PRIVATE_KEY --env contabo-k3s --repo mrjithendar/k8s-deployments < ~/.ssh/moks-lab
   ```
3. Run "Linux Lab - Desktop Management" with `moks-lab-install` (check mode on, then off). Its checks try the runner
   as `moks-lab` and print linux-lab's host key fingerprint.
4. Run "Lab secrets (contabo-k3s)". It writes Secret `linux-lab-ssh` in namespace `jithendar`: `id_ed25519`, `host`
   (the value of `LINUX_LAB_HOST`, `linux-lab.jithendar.com`) and `known_hosts` for that name (compare the fingerprint
   in its summary with step 3's).

moks-cms mounts that Secret (mode 0400) and calls, for example:

```bash
ssh -i /etc/linux-lab/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes \
  -o UserKnownHostsFile=/etc/linux-lab/known_hosts -o StrictHostKeyChecking=yes \
  "moks-lab@$(cat /etc/linux-lab/host)" run smoke    # host: linux-lab.jithendar.com
```

The name only finds the VPS; the key's `from=` limit still checks the address each connection comes from, so it
works from the k3s nodes only, whatever the DNS record says.

Tests are executables in [`roles/moks_lab/files/tests/`](../contabo-k3s/ansible/roles/moks_lab/files/tests): add one
there (lower-case name, prints its result, exits 0 on pass), merge, and run `moks-lab-install`; tests no longer in the
folder are removed. They run as `moks-lab` in an empty working directory with a clean environment, at low priority,
and are stopped after 30 minutes. Two come with it: `smoke` (the machine answers and has memory and disk) and
`desktop` (xrdp runs and RDP is on loopback only). If moks-cms ever adds egress network policies, allow TCP 22 to
linux-lab.

### Lab runner

linux-lab also runs the MOKS Lab runner (moks-cms `lab-runner/`, as the system user `moks-runner` in `moks-lab.slice`,
outbound HTTPS only), managed by "Linux Lab - Runner Management": install, register, verify. Setup, the secret
`MOKS_LAB_RUNNER_ENROLL_KEY` and every action: [linux-lab-runner.md](linux-lab-runner.md).

## Not covered

Not tested before the first install: Windows App on a real Mac or iPhone, the linux-lab VPS itself, the developer tools (their vendors' key
fingerprints are pinned in the role and checked; a mismatch stops the install), and a real k3s node. The role was
tested end to end on a throwaway Ubuntu 24.04 machine with a real RDP sign-in to GNOME.
