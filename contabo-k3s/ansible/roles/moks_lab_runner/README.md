# moks_lab_runner

Installs and runs the MOKS Lab runner (moks-cms `lab-runner/`, Phase 17, KAN-190) on linux-lab, as the contract in
moks-cms `docs/engineering/lab-runner-protocol.md` lays it out (section 4). Run by "Linux Lab - Runner Management"
(`.github/workflows/linux-lab-runner.yml`) through `linux-lab-runner.yml`, with `-e runner_action=<action>`.

- `moks-runner`: system user and group, home `/var/lib/moks-lab-runner` (0700, its state), shell `/usr/sbin/nologin`,
  password locked, no SSH key, no sudo rule, in no group but its own.
- Code: `/opt/moks-lab-runner/releases/<release>` (root's), `current` and `previous` symlinks, the three newest
  releases kept. `<release>` is the first 12 characters of the moks-cms commit (`runner_release`, checked).
- `/etc/moks-lab-runner/runner.toml` (root:moks-runner 0640): server URL (https only), name, heartbeat, state dir.
- `moks-lab-runner.service` runs `serve` as moks-runner in `moks-lab.slice` (MemoryHigh 1G, MemoryMax 1536M,
  CPUQuota 200%, TasksMax 512 by default), hardened (ProtectSystem=strict, ProtectHome=yes, no capabilities, ...). It
  is enabled at install but starts only once `register` has written the credential (`ConditionPathExists`).
- Every runner command runs as moks-runner (`become_user`, through sudo as root; no sudoers entry is added). The
  enrolment key is read from `MOKS_LAB_RUNNER_ENROLL_KEY` in the register task only (`no_log`) and handed to the
  runner on standard input; it is never written to the host.
- `preflight` and `status` change nothing. Every other action ends with the checks (filter `mlr_judge`): the layout,
  the hardening and the slice as systemd has them, the registration, the service, the runner's `verify` where it ran,
  and that the personal desktop account, its home and its slice are exactly as before the run.
- `upgrade` switches back to the release that ran before if the service does not stay up or `verify` fails, and
  stops saying so. `rollback` swaps `current` and `previous`. `uninstall` (needs `runner_confirm` =
  `uninstall moks-lab-runner`) unregisters when it can and removes only what this role created.

It never touches the desktop user, its home, xrdp, GNOME, nftables, ufw, sshd or the other linux-lab roles' files.
Setup and use: [docs/linux-lab-runner.md](../../../../docs/linux-lab-runner.md).
