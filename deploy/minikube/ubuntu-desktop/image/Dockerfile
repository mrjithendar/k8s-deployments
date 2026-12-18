# Ubuntu 24.04 engineering desktop over RDP for the GUI node (deploy/minikube/ubuntu-desktop,
# docs/contabo-worker-4-desktop.md): Xfce on xrdp/xorgxrdp. One user, whose password comes from a Kubernetes Secret at
# every start. Two stages:
#   desktop      the desktop alone (Xfce, its apps, Firefox, xrdp). A disposable GUI pod for Lab automation can be
#                built from this target (docker build --target desktop) without the personal tools below.
#   engineering  the desktop plus the engineering tools. The last stage, so it is what the chart runs.
#
# Built for linux/amd64 (the Contabo nodes) by .github/workflows/build-ubuntu-desktop-image.yml and pushed as
# ghcr.io/mrjithendar/ubuntu-desktop:noble-<first 12 hex of the SHA-256 of this directory's files>. The chart's
# values.yaml must name that tag (the workflow fails the change otherwise) and the digest of the push, which the
# workflow proposes in a pull request of its own.
#
# What is verified and how (every download is checked before it is used):
#   Ubuntu packages        Ubuntu's signed archive (gh, Go, Ansible, FFmpeg, asciinema and the desktop come from here)
#   Firefox, VS Code       their vendors' APT repositories, whose keys are checked against the published fingerprints
#   kubectl, Terraform,    pinned versions, checked against the SHA-256 written below
#   Node.js
#   Claude Code            not in the image: desktop-start installs it into the user's home on the volume with
#                          Anthropic's native installer (https://claude.ai/install.sh), which checks the binary against
#                          the SHA-256 in the release's manifest.json; it then updates itself there
#   uv, yq                 copied from their publishers' images on ghcr.io, pinned by digest
#   Helm                   pinned version, checked against the .sha256sum Helm publishes next to it (not pinned here:
#                          get.helm.sh could not be read when this was written; a follow-up pins it)
#
# The base is LinuxServer's Ubuntu 24.04 image on ghcr.io (this digest is its linux/amd64 image). Its own init (s6) is
# not used: ENTRYPOINT below replaces it.
FROM --platform=linux/amd64 ghcr.io/linuxserver/baseimage-ubuntu:noble@sha256:7b9857caeb02d7b62667a6bb07a67017453f5c4f2189ccac5f748d5da3575555 AS desktop

LABEL org.opencontainers.image.source="https://github.com/mrjithendar/k8s-deployments" \
      org.opencontainers.image.description="Ubuntu 24.04 Xfce engineering desktop over xrdp (TLS only)"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

# Mozilla's own APT repository for Firefox (Ubuntu's firefox package is a snap, which needs systemd).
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
      xrdp xorgxrdp xfce4 xfce4-terminal thunar mousepad xarchiver xfce4-screenshooter xfce4-clipman-plugin \
      dbus dbus-x11 xauth x11-xserver-utils firefox \
      fonts-dejavu-core fonts-liberation2 fonts-noto-core locales tini openssl iproute2 procps \
 && locale-gen en_US.UTF-8 \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

COPY desktop-start desktop-remote-control moks-lab-evidence /usr/local/bin/
COPY startwm.sh /etc/xrdp/startwm.sh
# Xfce's system defaults for a remote desktop: no compositing, outlines instead of live window moves. Users' own
# settings (in their home, on the volume) override them.
COPY xfwm4.xml /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml

# TLS only: no RDP standard security (its RC4 encryption), and no TLS below 1.2. The certificate and key live on the
# volume (/var/lib/desktop/tls), made at first start, so clients can pin them across restarts. No root logins.
#
# For clients far from the server (India and Singapore to Europe): 24-bit colour, compression and the bitmap cache on;
# no sound, drive or printer redirection. Sessions are kept when the client disconnects, with no time limit, and a
# client reconnects to the same session whatever its window size (Policy=UB: one session per user and colour depth;
# max_bpp keeps every client at 24). The clipboard channel is switched at start (DESKTOP_CLIPBOARD).
# xrdp keeps its own ports: 3389 in [Globals], and -1 for the Xorg session, so xrdp asks sesman for the session's
# X server (a port of 3389 there would make xrdp connect to itself).
RUN set -eux; \
    ini=/etc/xrdp/xrdp.ini; ses=/etc/xrdp/sesman.ini; \
    sed -i -E \
      -e 's|^security_layer=.*|security_layer=tls|' \
      -e 's|^certificate=.*|certificate=/var/lib/desktop/tls/cert.pem|' \
      -e 's|^key_file=.*|key_file=/var/lib/desktop/tls/key.pem|' \
      -e 's|^ssl_protocols=.*|ssl_protocols=TLSv1.2, TLSv1.3|' \
      -e 's|^max_bpp=.*|max_bpp=24|' \
      -e 's|^bitmap_cache=.*|bitmap_cache=true|' \
      -e 's|^bitmap_compression=.*|bitmap_compression=true|' \
      -e 's|^bulk_compression=.*|bulk_compression=true|' \
      -e 's|^rdpdr=.*|rdpdr=false|' \
      -e 's|^rdpsnd=.*|rdpsnd=false|' \
      -e 's|^rail=.*|rail=false|' \
      -e 's|^xrdpvr=.*|xrdpvr=false|' "$ini"; \
    for line in 'security_layer=tls' 'ssl_protocols=TLSv1.2, TLSv1.3' 'certificate=/var/lib/desktop/tls/cert.pem' \
                'key_file=/var/lib/desktop/tls/key.pem' 'max_bpp=24' 'rdpdr=false' 'rdpsnd=false' 'cliprdr=true'; do \
      grep -qx "$line" "$ini"; \
    done; \
    test "$(awk -F= '/^\[/ {section = $0} $1 == "port" {print section "=" $2}' "$ini" | grep -E '^\[(Globals|Xorg)\]=')" \
      = "$(printf '[Globals]=3389\n[Xorg]=-1')"; \
    sed -i -E \
      -e 's|^AllowRootLogin=.*|AllowRootLogin=false|' \
      -e 's|^Policy=.*|Policy=UB|' \
      -e 's|^KillDisconnected=.*|KillDisconnected=false|' \
      -e 's|^DisconnectedTimeLimit=.*|DisconnectedTimeLimit=0|' \
      -e 's|^IdleTimeLimit=.*|IdleTimeLimit=0|' "$ses"; \
    for line in 'AllowRootLogin=false' 'Policy=UB' 'KillDisconnected=false' 'DisconnectedTimeLimit=0'; do \
      grep -qx "$line" "$ses"; \
    done; \
    chmod 0755 /usr/local/bin/desktop-start /usr/local/bin/desktop-remote-control /etc/xrdp/startwm.sh; \
    if id -u ubuntu >/dev/null 2>&1; then userdel ubuntu; fi; \
    useradd -M -d /home/desktop -u 1000 -U -s /bin/bash desktop; \
    ! command -v sudo

EXPOSE 3389
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/desktop-start"]


FROM ghcr.io/astral-sh/uv:0.13.17@sha256:8a8ced7a249d54afdfd379333702f195b60da67fed5c8889770fb02202ac6919 AS uv
FROM ghcr.io/mikefarah/yq:4.55.1@sha256:81391c62d49cfc1a6be02521edecf1ad096122868317d933d8e6b4fac43aa8e9 AS yq


FROM desktop AS engineering

ARG MICROSOFT_KEY_FINGERPRINT=BC528686B50D79E339D3721CEB3E94ADBE1229CF
ARG VSCODE_VERSION=1.151.0-1797318014
ARG KUBECTL_VERSION=v1.37.2
ARG KUBECTL_SHA256=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
ARG TERRAFORM_VERSION=1.16.6
ARG TERRAFORM_SHA256=38034b38d03096399a7a1264a14561a8029b2b496fd1f169452656e53968f1b7
ARG NODE_VERSION=v26.15.0
ARG NODE_SHA256=8cca2e7a67e8e7d21ba7929638b18c5ad1c77a3229c1105b687dd1522b7c3fc6
ARG HELM_VERSION=v4.3.2

# Ubuntu's own packages, then VS Code from Microsoft's repository.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git gh python3 python3-pip python3-venv golang-go ansible \
      wget jq vim nano unzip zip xz-utils htop tmux tree ffmpeg asciinema \
      libatomic1 \
 && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc -o /etc/apt/keyrings/packages.microsoft.asc \
 && test "$(gpg --show-keys --with-colons /etc/apt/keyrings/packages.microsoft.asc | awk -F: '$1 == "fpr" {print $10; exit}')" = "$MICROSOFT_KEY_FINGERPRINT" \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/packages.microsoft.asc] https://packages.microsoft.com/repos/code stable main" > /etc/apt/sources.list.d/vscode.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends "code=$VSCODE_VERSION" \
 && apt-get purge -y gnupg \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    tmp="$(mktemp -d)"; cd "$tmp"; \
    curl -fsSLo kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"; \
    echo "${KUBECTL_SHA256}  kubectl" | sha256sum -c -; \
    install -m 0755 kubectl /usr/local/bin/kubectl; \
    curl -fsSLo terraform.zip "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"; \
    echo "${TERRAFORM_SHA256}  terraform.zip" | sha256sum -c -; \
    unzip -q terraform.zip terraform; install -m 0755 terraform /usr/local/bin/terraform; \
    curl -fsSLo helm.tgz "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"; \
    echo "$(curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz.sha256sum" | cut -d' ' -f1)  helm.tgz" | sha256sum -c -; \
    tar -xzf helm.tgz linux-amd64/helm; install -m 0755 linux-amd64/helm /usr/local/bin/helm; \
    curl -fsSLo node.tar.xz "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-x64.tar.xz"; \
    echo "${NODE_SHA256}  node.tar.xz" | sha256sum -c -; \
    tar -xJf node.tar.xz -C /usr/local --strip-components=1 --no-same-owner \
      --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE'; \
    cd /; rm -rf "$tmp"

COPY --from=uv /uv /uvx /usr/local/bin/
COPY --from=yq /usr/bin/yq /usr/local/bin/yq

# Claude Code lives in the user's home (~/.local/bin/claude, a link into ~/.local/share/claude/versions), where it
# updates itself; ~/.local/bin is put first on PATH for login shells here and for the RDP session in startwm.sh. Kustomize
# is `kubectl kustomize`. Shortcuts for the desktop, copied into a home once (desktop-start) under stable names: a package
# may rename its own file (VS Code 1.151 ships com.microsoft.VSCode.desktop, no longer code.desktop).
# The system D-Bus (desktop-start runs it) must survive the autoremove above: its config and user are checked last.
RUN set -eux; \
    printf '%s\n' '# Claude Code and other per-user tools (desktop-start installs Claude Code there).' \
      'case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac' \
      > /etc/profile.d/local-bin.sh; \
    install -d -m 0755 /usr/local/share/ubuntu-desktop/shortcuts; \
    for entry in code:com.microsoft.VSCode,code xfce4-terminal:xfce4-terminal firefox:firefox,org.mozilla.firefox; do \
      name="${entry%%:*}"; files="${entry#*:}"; found=; \
      for file in ${files//,/ }; do \
        if [[ -f "/usr/share/applications/$file.desktop" ]]; then found="/usr/share/applications/$file.desktop"; break; fi; \
      done; \
      [[ -n "$found" ]] || { echo "no .desktop file for $name:" >&2; ls /usr/share/applications >&2; exit 1; }; \
      install -m 0755 "$found" "/usr/local/share/ubuntu-desktop/shortcuts/$name.desktop"; \
    done; \
    for tool in git gh python3 go ansible kubectl helm terraform node npm code uv yq jq ffmpeg asciinema curl runuser tmux; do \
      command -v "$tool" >/dev/null; \
    done; \
    test -z "$(command -v claude || true)"; test -z "$(grep DISABLE_AUTOUPDATER /etc/environment || true)"; \
    test -f /usr/share/dbus-1/system.conf; getent passwd messagebus >/dev/null
