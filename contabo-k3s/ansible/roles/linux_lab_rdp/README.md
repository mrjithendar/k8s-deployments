# linux_lab_rdp

Direct RDP to the linux-lab desktop from a list of IPv4 addresses (`linux-lab/rdp-allowed-ips.txt` in this
repository, no variable or secret), with no SSH tunnel. Run by "Linux Lab - RDP allow-list" whenever that file changes
on master, and by the `rdp-allow` action of "Linux Lab - Desktop Management", through `linux-lab-rdp.yml`; how to use it is
in [docs/contabo-worker-desktop.md](../../../../docs/contabo-worker-desktop.md#direct-rdp-from-your-own-addresses-no-tunnel).

Why it is built this way:

- **xrdp stays on 127.0.0.1.** The SSH tunnel and Guacamole depend on it, and roles/linux_desktop refuses public
  bind addresses. A systemd socket on the public IPv4 address (only that address: binding 0.0.0.0 would clash with
  xrdp's loopback socket) hands each connection to xrdp with `systemd-socket-proxyd`, as a dynamic user.
- **Its own nftables table, nothing else.** `inet linux_lab_rdp` drops port 3389 from every source not in the set
  `allowed` and lets loopback through. It replaces only itself (`delete table` in the file) and never flushes the
  ruleset, so Docker's rules and ufw are untouched. `nftables.service` and `/etc/nftables.conf` are not used: the
  stock file flushes everything at boot.
- **Never open without the list.** `linux-lab-rdp-firewall.service` loads the table early at boot (after the local file systems, before
  sockets; no ordering on the network, which systemd could drop to break a cycle); the
  socket has `BindsTo=` and `After=` on it. The run loads the table, checks that the set holds exactly the list, and
  only then starts the socket.
- **The list is checked first.** IPv4 only, nothing wider than a /16, no 0.0.0.0 or loopback, at most 200 entries, `#` starts a comment;
  overlapping entries are merged (nftables refuses overlaps). Errors name an entry's position, never its address.
- **Addresses stay out of the logs.** (The file itself is public, as the repository is.) Tasks that hold the list or the VPS's address use `no_log`; the workflow runs
  without `--diff` and filters every line.
- **Empty list: closed and removed.** Units, table and file go; xrdp is as it was before the role ran.
