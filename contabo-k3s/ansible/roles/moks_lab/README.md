# moks_lab

Lets moks-cms run lab tests on linux-lab over SSH as `moks-lab`, and nothing else.

- `moks-lab`: password locked, no privileged groups, home 0700. A shell exists only so sshd can start the forced
  command.
- One key in `/etc/ssh/moks-lab/moks-lab.keys` (root's): `restrict,from="<MOKS_LAB_ALLOWED_FROM>",command=...`.
  `from=` takes single addresses or networks no wider than /24 (IPv4) or /56 (IPv6), never empty.
- `/etc/ssh/sshd_config.d/40-moks-lab.conf`: a `Match User moks-lab` block with `ForceCommand`, no terminal, no
  forwarding, key only. It sorts before the desktop's `50-linux-desktop.conf`, so sshd takes these values for moks-lab;
  the desktop user and root are unchanged (the checks compare).
- `/usr/local/sbin/moks-lab-run` accepts `list` and `run <name> [arg ...]` (plain words only), runs root-owned tests
  from `/opt/moks-lab/tests` with a clean environment, an empty working directory, `nice` and a time limit.
- `moks-lab-remove` deletes all of it, and the account only if this role created it.

Setup and how moks-cms calls it: [docs/contabo-worker-desktop.md](../../../../docs/contabo-worker-desktop.md#moks-cms-lab-tests-on-linux-lab).
