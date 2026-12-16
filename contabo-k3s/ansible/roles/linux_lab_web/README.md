# linux_lab_web

Browser access to the linux-lab desktop (role `linux_desktop`, standalone mode) at `https://lab-desktop.jithendar.com`:
[Apache Guacamole](https://guacamole.apache.org/) and its guacd, and cloudflared, in Docker on the VPS.

- Every container uses the host's network and listens on 127.0.0.1 only: Tomcat through `files/server.xml`
  (shutdown port off), guacd through `-b 127.0.0.1`, cloudflared's metrics through `--metrics 127.0.0.1:…`.
  No port is published, and the firewall, sshd and xrdp are not touched.
- cloudflared dials out to Cloudflare over TCP (`--protocol http2`: QUIC would hold a UDP socket on every address).
  Cloudflare Access in front of the tunnel decides who reaches Guacamole at all.
- Guacamole has one user (`user-mapping.xml`, password as SHA-256) and one RDP connection, to xrdp on 127.0.0.1,
  which reuses the Guacamole login, so one password opens the desktop.
- The tunnel token lives in `/etc/linux-lab-web/cloudflared.env` (root, 0600) and the user mapping is readable only by
  root and the Guacamole container's group. Tasks that handle them use `no_log`.
- `web-remove` stops and removes the containers and images, then purges only the packages `web-install` recorded in
  `/var/lib/linux-lab-web/installed-packages`, without autoremove.

Actions (`linux_lab_web_action`): `web-install`, `web-status` (read only), `web-remove` (needs
`linux_lab_web_confirm_remove: web-remove linux-lab`). Each ends with the checks in `tasks/checks.yml` and a report.
Run it through `.github/workflows/linux-lab-desktop.yml`; the setup steps are in
[docs/contabo-worker-desktop.md](../../../../docs/contabo-worker-desktop.md#browser-access-lab-desktopjithendarcom).
