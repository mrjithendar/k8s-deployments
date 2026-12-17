# Ubuntu 24.04 desktop over RDP for the GUI node (deploy/minikube/ubuntu-desktop, docs/contabo-worker-4-desktop.md):
# Xfce on xrdp/xorgxrdp, Firefox. One user, whose password comes from a Kubernetes Secret at every start.
#
# Built for linux/amd64 (the Contabo nodes) by .github/workflows/build-ubuntu-desktop-image.yml and pushed as
# ghcr.io/mrjithendar/ubuntu-desktop:noble-<first 12 hex of the SHA-256 of this directory's files>. The chart's
# values.yaml must name that tag (the workflow fails the change otherwise) and the digest the push printed.
#
# The base is LinuxServer's Ubuntu 24.04 image on ghcr.io (an index; this digest has a linux/amd64 manifest). Its own
# init (s6) is not used: ENTRYPOINT below replaces it.
FROM --platform=linux/amd64 ghcr.io/linuxserver/baseimage-ubuntu:noble@sha256:7b9857caeb02d7b62667a6bb07a67017453f5c4f2189ccac5f748d5da3575555

LABEL org.opencontainers.image.source="https://github.com/mrjithendar/k8s-deployments" \
      org.opencontainers.image.description="Ubuntu 24.04 Xfce desktop over xrdp (TLS only)"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

# Mozilla's own APT repository for Firefox (Ubuntu's firefox package is a snap, which needs systemd). The key is
# checked against the fingerprint Mozilla publishes before APT trusts it.
ARG MOZILLA_KEY_FINGERPRINT=35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
 && install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg -o /etc/apt/keyrings/packages.mozilla.org.asc \
 && test "$(gpg --show-keys --with-colons /etc/apt/keyrings/packages.mozilla.org.asc | awk -F: '$1 == "fpr" {print $10; exit}')" = "$MOZILLA_KEY_FINGERPRINT" \
 && echo "deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main" > /etc/apt/sources.list.d/mozilla.list \
 && printf 'Package: *\nPin: origin packages.mozilla.org\nPin-Priority: 1000\n' > /etc/apt/preferences.d/mozilla \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      xrdp xorgxrdp xfce4 xfce4-terminal dbus-x11 xauth x11-xserver-utils \
      firefox fonts-dejavu-core locales tini openssl iproute2 \
 && locale-gen en_US.UTF-8 \
 && apt-get purge -y gnupg \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

COPY desktop-start /usr/local/bin/desktop-start
COPY startwm.sh /etc/xrdp/startwm.sh

# TLS only: no RDP standard security (its RC4 encryption), and no TLS below 1.2. The certificate and key live on the
# volume (/var/lib/desktop/tls), made at first start, so clients can pin them across restarts. No root logins.
RUN set -eux; \
    ini=/etc/xrdp/xrdp.ini; \
    sed -i -E \
      -e 's|^security_layer=.*|security_layer=tls|' \
      -e 's|^certificate=.*|certificate=/var/lib/desktop/tls/cert.pem|' \
      -e 's|^key_file=.*|key_file=/var/lib/desktop/tls/key.pem|' \
      -e 's|^ssl_protocols=.*|ssl_protocols=TLSv1.2, TLSv1.3|' \
      -e 's|^port=.*|port=3389|' "$ini"; \
    grep -qx 'security_layer=tls' "$ini"; grep -qx 'ssl_protocols=TLSv1.2, TLSv1.3' "$ini"; \
    grep -qx 'certificate=/var/lib/desktop/tls/cert.pem' "$ini"; grep -qx 'key_file=/var/lib/desktop/tls/key.pem' "$ini"; \
    sed -i -E 's|^AllowRootLogin=.*|AllowRootLogin=false|' /etc/xrdp/sesman.ini; \
    grep -qx 'AllowRootLogin=false' /etc/xrdp/sesman.ini; \
    chmod 0755 /usr/local/bin/desktop-start /etc/xrdp/startwm.sh; \
    if id -u ubuntu >/dev/null 2>&1; then userdel ubuntu; fi; \
    useradd -M -d /home/desktop -u 1000 -U -s /bin/bash desktop

EXPOSE 3389
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/desktop-start"]
