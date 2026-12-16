# MOKS Lab runner on linux-lab (retired)

> **Retired (moks-cms decision D-405, Jira KAN-204).** Lab Jobs now run as Kubernetes Jobs on linux-lab as a dedicated,
> tainted k3s worker: see [`linux-lab-worker.md`](linux-lab-worker.md). "Linux Lab - Runner Management" now offers only
> `status` and `uninstall`, to see and remove a runner installed earlier; `install`, `register`, `upgrade` and the other
> actions are gone, and so is the enrolment key. The rest of this page describes the runner as it was.

The MOKS Lab runner (Phase 17, KAN-190) is moks-cms's `lab-runner/` program on the linux-lab VPS. It runs as its own
system user `moks-runner`, in its own slice, and only calls out to the site over HTTPS: nothing connects in to it. In
this phase it installs, registers and sends heartbeats; jobs come in Phase 18. The contract between the runner, the
site and this repository is moks-cms
[`docs/engineering/lab-runner-protocol.md`](https://github.com/mrjithendar/moks-cms/blob/master/docs/engineering/lab-runner-protocol.md).

| Part | Path |
| --- | --- |
| Workflow | [`.github/workflows/linux-lab-runner.yml`](../.github/workflows/linux-lab-runner.yml), "Linux Lab - Runner Management" |
| Playbook (pins the host) | [`contabo-k3s/ansible/linux-lab-runner.yml`](../contabo-k3s/ansible/linux-lab-runner.yml) |
| Role | [`contabo-k3s/ansible/roles/moks_lab_runner`](../contabo-k3s/ansible/roles/moks_lab_runner/README.md) |

The personal desktop (its account, home and slice), xrdp, SSH, the firewall and the other linux-lab roles are not
changed; every run checks that the desktop account and its slice are exactly as they were before it.

## Secrets and variables

In environment `contabo-k3s`, besides the `LINUX_LAB_*` settings the desktop workflow already uses:

| Name | Kind | What |
| --- | --- | --- |
| `MOKS_LAB_RUNNER_ENROLL_KEY` | secret | A site API key with the scope `lab:runner-enroll`, made by an admin on the site's API keys page. Read by `register` only: it reaches that step only, goes to the runner on standard input and is never written to linux-lab or printed. The runner gets its own credential; the key can be revoked afterwards. |
| `MOKS_LAB_RUNNER_SERVER_URL` | variable, optional | The site the runner calls, `https://` only. Default `https://jithendar.com`. |

```bash
gh secret set MOKS_LAB_RUNNER_ENROLL_KEY --env contabo-k3s --repo mrjithendar/k8s-deployments
```

## First install

Run "Linux Lab - Runner Management" from master, each action first with check mode on, then off:

1. `preflight` (read only): Ubuntu 24.04, Python 3.12 or newer, systemd, free disk and memory.
2. `install` (with `moks_cms_ref`, default `master`): the account, `/opt/moks-lab-runner/releases/<release>` (the first
   12 characters of the moks-cms commit), the configuration, `moks-lab.slice` and `moks-lab-runner.service`. The
   service is enabled but waits for a credential.
3. `register`: the runner registers as `linux-lab` with the enrolment key, the service starts, and `verify` runs.
4. `verify`: the runner's probes, the site's view of it and one heartbeat. The runner then shows on the site.

## Actions

| Action | What it does |
| --- | --- |
| `preflight`, `status` | Read only. `status` reports the release, the registration, the service, the hardening and the slice limits. |
| `install` | As above; safe to run again (also brings the units and configuration up to date). |
| `configure` | Rewrites the configuration only (server URL, name); restarts the runner if it runs. |
| `register` | Registers (again: the old credential stops working), starts the service, verifies. |
| `verify`, `restart` | The runner's own verify; restart restarts the service, then verifies. |
| `upgrade` | Installs `moks_cms_ref` as a new release, keeps the running one as `previous`, restarts and verifies; if that fails it switches back by itself and the run fails saying so. |
| `rollback` | Swaps `current` and `previous`, restarts and verifies. |
| `pause`, `resume` | The runner keeps sending heartbeats while paused but takes no jobs. |
| `unregister` | Unregisters from the site (not registered counts as done) and stops the service. |
| `uninstall` | Needs `confirm_uninstall` = `uninstall moks-lab-runner`. Unregisters when it can, then removes the units, the slice, `/opt/moks-lab-runner`, `/etc/moks-lab-runner`, `/var/lib/moks-lab-runner` and the account. |

The workflow shares the desktop workflow's queue, so the two never run on linux-lab at the same time.
