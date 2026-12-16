# linux_desktop

Ubuntu GNOME, reached over private RDP, on one k3s worker that stays a production worker. Run only by
`../../desktop.yml`, which pins the host to `worker-3`, and that only by the manual workflow
`.github/workflows/contabo-worker-desktop.yml`. The same role also serves a standalone machine outside the cluster
(`linux_desktop_kubernetes_node: false`): `../../linux-lab.yml`, run only by `.github/workflows/linux-lab-desktop.yml`,
leaves out the Kubernetes API, the pod and k3s-agent checks and the kubelet reservation, and stops if k3s runs there. How to use it, connect and recover: [docs/contabo-worker-desktop.md](../../../../docs/contabo-worker-desktop.md).

## Design

| Choice | Why |
| --- | --- |
| GNOME on Xorg through **xrdp + xorgxrdp** | Headless (no monitor, no display manager), works with Microsoft's Windows App on macOS and iOS, clipboard, dynamic resolution, and a disconnected session that keeps running and comes back on reconnect. GNOME Remote Desktop needs a running GNOME session or GDM, and is a second RDP server: it is forbidden. |
| RDP on **127.0.0.1:3389** only, reached by an SSH tunnel | No firewall change at all (`prepare.yml` owns UFW and is not touched), nothing new listening on the network. A private address is possible but needs `linux_desktop_allow_private_bind` and must be one of the node's private addresses. A public address is refused. |
| `ubuntu-desktop-minimal` + listed GNOME apps, **no Recommends** | Recommends would bring NetworkManager, CUPS, Avahi, BlueZ, ModemManager, apport and GNOME Remote Desktop. `apt-get install --simulate` runs first; the install stops if apt would remove anything, install a forbidden package or upgrade a protected one (systemd, kernel, SSH, netplan, containerd, k3s, ...). |
| `dpkg-divert` of `/lib/netplan/00-network-manager-all.yaml` | `ubuntu-settings`, a hard dependency, ships it; it makes NetworkManager the renderer of every interface at the next `netplan apply` or reboot, and the node has no NetworkManager. The package's copy lands as `<path>.linux-desktop`, which netplan ignores. |
| No daemon restart during apt | `/usr/sbin/policy-rc.d` returns 101 while apt runs, `needrestart` is held, gdm3 is masked. xrdp is started by the role afterwards. |
| systemd limits on `user-<uid>.slice` | Every process of the desktop user (Xorg included): `MemoryHigh` 4G, `MemoryMax` 5G, `CPUQuota` 200%, `CPUWeight`/`IOWeight` 50, `TasksMax`. The kernel OOM-kills the desktop, not the pods. |
| kubelet `system-reserved` is a separate action | It restarts k3s-agent, so it has its own action, its own flag (`linux_desktop_allow_k3s_agent_restart`) and its own report. Running pods keep running through an agent restart. |
| A record on the node | `/var/lib/linux-desktop/` lists the packages the role installed, the files it created, the units it masked, the files it diverted and the netplan renderers before the first install. `/var/backups/linux-desktop/` holds copies taken before the first change, never overwritten. Uninstall goes by these alone. |

## Tasks

| File | Does |
| --- | --- |
| `main.yml` | Validates the action, then runs the action's files below. |
| `facts.yml` | `files/node-probe.py` on the node (OS, memory, disk, listeners, netplan, units, packages) and `files/kube-probe.py` on the control-plane node (Ready, conditions, pods and requests, PVs, `kubectl top`, Prometheus history), GET requests only. |
| `preflight.yml` | The checks and thresholds in `defaults/main.yml`; an APT simulation; the preflight report. Blocks the install on any problem. |
| `backup.yml`, `apt-guard.yml`, `apt-install.yml`, `apt-repository.yml` | First-time backup, the guarded apt run and its record, vendor repositories with key fingerprints checked. |
| `install.yml`, `configure.yml` | Packages and diversions; xrdp, sesman, the session start script, dconf defaults, no sleep, logind. |
| `users.yml` | The desktop user (no privileged groups, password hash set at creation and by `rotate-password` only), optional `moks-lab`. |
| `remote-access.yml` | The SSH `Match` block: key only, only a forward to the RDP port, no shell. |
| `resources.yml`, `reservations.yml` | Slice limits; the kubelet reservation drop-in with rollback if the agent does not come back Ready. |
| `healthcheck.yml` | SSH over a separate connection, k3s, node conditions, network, firewall, listeners, credentials not readable by the desktop user, limits; compares with the state before the run. |
| `uninstall.yml` | Purges only recorded packages, removes recorded files and diversions, restores backups, keeps home directories, locks the user. Never `apt autoremove` without a list. |
| `status.yml`, `restart-rdp.yml`, `report.yml` | Read-only status, xrdp restart, Markdown reports for the run's summary. |

## Variables

All in `defaults/main.yml`, with comments. From the environment (the workflow sets them):

| Variable | From |
| --- | --- |
| `linux_desktop_password_hash` | `DESKTOP_PASSWORD_HASH`, a crypt(3) hash; never a password |
| `linux_desktop_ssh_public_key` | `DESKTOP_SSH_PUBLIC_KEY` |
| `linux_desktop_report_dir` | `DESKTOP_REPORT_DIR` |

## Tests

`tests/test_contabo_desktop.py` (filters, templates, workflow guards); `contabo-k3s/test-playbooks.sh` (syntax check);
`contabo-k3s/desktop-session-test.sh` (a real RDP login, run by the workflow after a change).
