#!/usr/bin/env bash
# Tests the built desktop image the way the chart runs it, with a real RDP client (FreeRDP under Xvfb), on a GitHub
# runner: .github/workflows/build-ubuntu-desktop-image.yml runs it before anything is pushed.
#   usage: image-test.sh <image>      needs docker, xfreerdp (freerdp2-x11) and xvfb-run (xvfb)
#
# A TCP connection is not taken as proof: each check logs in, or looks at the session's own processes.
#   restrictions    every capability dropped but the chart's, no privilege escalation, 2 CPUs and 4Gi like the limits
#   TLS only        RDP selects TLS, and refuses a client without it; root cannot log in; no sudo
#   secrets         the password comes from the mounted file, never reaches the log, and the desktop user cannot read
#                   the file; no Kubernetes token is mounted
#   login           the right password opens an Xfce session; a wrong one does not
#   apps            Firefox renders a page, VS Code starts as the user, the tools answer
#   Claude Code     the first start installs it into the user's home with Anthropic's installer (needs the internet),
#                   owned by the user and able to update itself; a new container keeps it and does not reinstall it
#   Remote Control  its loop runs as the user and, with nobody signed in, waits and starts nothing (signing in is the
#                   owner's, so the running case is checked on the pod: docs/contabo-worker-4-desktop.md)
#   reconnect       a client that disconnects leaves the session running; the next one gets the same session
#   persistence     files, the certificate and a deleted shortcut survive a new container on the same volume
#   rotation        after a new password and a restart, the old password no longer logs in and the new one does
# The checks are single-quoted on purpose: they run inside the container, not here.
# shellcheck disable=SC2016
set -euo pipefail
image="$1"
port=13389
work="$(mktemp -d)"
pids=()
failures=0
cleanup() {
  pkill -f "xfreerdp.*:$port" 2>/dev/null || true
  if docker inspect desktop >/dev/null 2>&1 && ! running; then report_stopped; fi
  docker rm -f desktop >/dev/null 2>&1 || true
  # The container writes the home and the certificate as its own users, so the runner's user cannot remove them.
  rm -rf "$work" 2>/dev/null || sudo rm -rf "$work"
}
trap cleanup EXIT

pass() { echo "ok: $*"; echo "- ok: $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
fail() { echo "::error::$*"; echo "- **failed:** $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; failures=$((failures + 1)); }
check() { local what="$1"; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }
in_desktop() { docker exec desktop bash -c "$1"; }
as_user() { docker exec -u desktop -e HOME=/home/desktop -w /home/desktop desktop bash -lc "$1"; }

# A random password of letters and digits. The caller masks it in the job log: whatever this function prints becomes the
# password, so the ::add-mask:: line must not come from here (it once made the password two lines long, and every
# login failed).
new_password() {
  local pw
  pw="$(openssl rand -base64 18 | tr -d '\n/+=')"
  [[ "$pw" =~ ^[A-Za-z0-9]{16,}$ ]] || { echo "::error::could not make a test password" >&2; return 1; }
  printf '%s' "$pw"
}

install -d -m 0700 "$work/secret" "$work/home" "$work/system"
password1="$(new_password)"
echo "::add-mask::$password1"
(umask 077; printf '%s' "$password1" > "$work/secret/password")

running() { [[ "$(docker inspect -f '{{.State.Running}}' desktop 2>/dev/null)" == true ]]; }
# Why the container stopped: its exit code, its own log and xrdp's logs (docker cp reads a stopped container).
report_stopped() {
  docker inspect -f 'The container stopped: exit code {{.State.ExitCode}}, OOM killed {{.State.OOMKilled}}, error "{{.State.Error}}"' desktop || true
  echo "--- container log"; docker logs desktop 2>&1 || true
  for log in /var/log/xrdp-sesman.log /var/log/xrdp.log; do
    echo "--- $log"; docker cp "desktop:$log" - 2>/dev/null | tar -xO 2>/dev/null | tail -n 40 || true
  done
}
# Ready when xrdp itself listens on 3389 inside the container. The published port alone proves nothing: Docker's proxy
# accepts connections on it whether or not anything listens behind it.
ready() {
  for _ in $(seq 60); do
    if ! running; then echo "::error::The container stopped while starting"; report_stopped; exit 1; fi
    if in_desktop 'ss -Hltn "sport = :3389" | grep -q .' 2>/dev/null; then return 0; fi
    sleep 2
  done
  docker logs desktop
  echo "::error::Nothing listens on 3389"; exit 1
}
start() {
  docker run -d --name desktop --platform linux/amd64 \
    --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID \
    --cap-add KILL --cap-add AUDIT_WRITE --security-opt no-new-privileges \
    --cpus 2 --memory 4g --shm-size 512m -e DESKTOP_CLIPBOARD=true \
    -v "$work/secret:/run/secrets/desktop:ro" -v "$work/home:/home" -v "$work/system:/var/lib/desktop" \
    -p "127.0.0.1:$port:3389" "$image" >/dev/null
  ready
}

# The server's answer to RDP's negotiation request for protocol byte $1 (octal escape): "2 1" TLS selected, "3 x" refused.
negotiate() {
  ( exec 3<>"/dev/tcp/127.0.0.1/$port"
    printf '\003\000\000\023\016\340\000\000\000\000\000\001\000\010\000%b\000\000\000' "$1" >&3
    timeout 10 head -c 19 <&3 | od -An -tu1 | tr -s ' \n' ' ' ) | awk '{print $12, $16}'
}

sessions() { in_desktop 'pgrep -c -x Xorg || true'; }
xorg_pid() { in_desktop 'pgrep -o -x Xorg || true'; }

# A client in the background: $1 password, $2 window size. Logs in on its own (xrdp uses the client's credentials).
connect() {
  xvfb-run -a -s '-screen 0 1600x1200x24' \
    xfreerdp /v:"127.0.0.1:$port" /u:desktop /p:"$1" /cert-ignore /sec:tls /size:"$2" /bpp:24 -sound -microphone \
    > "$work/freerdp.log" 2>&1 &
  pids+=($!)
}
disconnect() { pkill -f "xfreerdp.*:$port" 2>/dev/null || true; sleep 3; }
wait_for_session() {
  for _ in $(seq 45); do
    if in_desktop 'pgrep -u desktop -x xfce4-session >/dev/null && pgrep -u desktop -x xfwm4 >/dev/null'; then return 0; fi
    sleep 2
  done
  return 1
}

start
docker logs desktop
check "RDP selects TLS" test "$(negotiate '\001')" = "2 1"
check "RDP refuses a client without TLS" bash -c "[[ \"\$1\" == 3* ]]" _ "$(negotiate '\000')"
check "xrdp: TLS only, TLS 1.2 or later, no sound, drive or printer redirection" in_desktop '
  grep -qx "security_layer=tls" /etc/xrdp/xrdp.ini && grep -qx "ssl_protocols=TLSv1.2, TLSv1.3" /etc/xrdp/xrdp.ini &&
  grep -qx "rdpsnd=false" /etc/xrdp/xrdp.ini && grep -qx "rdpdr=false" /etc/xrdp/xrdp.ini && grep -qx "cliprdr=true" /etc/xrdp/xrdp.ini'
check "sesman: no root login, sessions kept on disconnect" in_desktop '
  grep -qx "AllowRootLogin=false" /etc/xrdp/sesman.ini && grep -qx "KillDisconnected=false" /etc/xrdp/sesman.ini &&
  grep -qx "Policy=UB" /etc/xrdp/sesman.ini'
check "no sudo in the image" in_desktop '! command -v sudo'
check "the desktop user cannot read the password file" bash -c '! docker exec -u desktop desktop cat /run/secrets/desktop/password >/dev/null 2>&1'
check "no Kubernetes service account token" in_desktop '! test -e /var/run/secrets/kubernetes.io'
check "memory limit enforced (4Gi)" test "$(in_desktop 'cat /sys/fs/cgroup/memory.max')" = 4294967296
check "CPU limit enforced (2 CPUs)" test "$(in_desktop 'cut -d" " -f1 /sys/fs/cgroup/cpu.max')" = 200000
check "home made, owned by the user, mode 750" test "$(in_desktop 'stat -c %U:%a /home/desktop')" = desktop:750
check "certificate and key on the volume, key not world-readable" in_desktop '
  test -s /var/lib/desktop/tls/cert.pem && test "$(stat -c %a /var/lib/desktop/tls/key.pem)" = 640'
check "Xfce compositing off by default" in_desktop 'grep -q "name=\"use_compositing\" type=\"bool\" value=\"false\"" /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml'

# Login with the right password: an Xfce session for the user.
connect "$password1" 1280x800
if wait_for_session; then pass "the password logs in and starts an Xfce session"; else
  fail "no Xfce session after logging in"; cat "$work/freerdp.log"; in_desktop 'tail -n 50 /var/log/xrdp-sesman.log /var/log/xrdp.log' || true
fi
first_xorg="$(xorg_pid)"
display="$(in_desktop "tr '\\0' ' ' < /proc/$first_xorg/cmdline | grep -oE ' :[0-9]+' | head -1 | tr -d ' '" || true)"
echo "session display: ${display:-unknown}"

check "Firefox renders a page as the user" as_user 'timeout 120 firefox --headless --screenshot /tmp/firefox.png about:blank >/dev/null 2>&1; test -s /tmp/firefox.png'
check "VS Code answers as the user" as_user 'code --version >/dev/null'
check "moks-lab-evidence answers as the user and refuses to run without its key" as_user 'moks-lab-evidence --help >/dev/null && ! moks-lab-evidence ticket 00000000-0000-0000-0000-000000000000 2>/dev/null'
# Installed in the background at first start: wait for it (the installer tries three times, a minute apart).
claude_installed() {
  for _ in $(seq 90); do
    if as_user 'test -x ~/.local/bin/claude' 2>/dev/null; then return 0; fi
    sleep 4
  done
  docker logs desktop 2>&1 | grep -i 'claude code' || true
  return 1
}
check "Claude Code installed in the user's home at first start" claude_installed
check "Claude Code answers as the user, from the home, with auto-update on" as_user '
  claude --version && test "$(command -v claude)" = "$HOME/.local/bin/claude" &&
  case "$(readlink -f ~/.local/bin/claude)" in "$HOME"/.local/share/claude/versions/*) ;; *) exit 1 ;; esac &&
  test "$(stat -c %U "$(readlink -f ~/.local/bin/claude)")" = desktop && test -z "${DISABLE_AUTOUPDATER:-}" &&
  ! test -e /usr/local/bin/claude'
# Remote Control (desktop-remote-control): runs as the user, never as root, and with nobody signed in here it waits and
# starts nothing. It looks every 30 seconds, so give it two looks after the install.
remote_control_waits() {
  for _ in $(seq 30); do
    if docker logs desktop 2>&1 | grep -qF 'Remote Control: not signed in, so not started'; then return 0; fi
    sleep 4
  done
  docker logs desktop 2>&1 | grep -F 'Remote Control' || true
  return 1
}
check "Remote Control runs as the user, and waits for a sign-in without starting" remote_control_waits
check "Remote Control: its loop is the user's, nothing started while signed out, a log in the home" bash -c '
  docker exec desktop pgrep -u desktop -f "^[^ ]*bash /usr/local/bin/desktop-remote-control" >/dev/null &&
  ! docker exec desktop pgrep -u root -f "^[^ ]*bash /usr/local/bin/desktop-remote-control" >/dev/null &&
  ! docker exec desktop pgrep -f "claude remote-control" >/dev/null &&
  docker exec -u desktop desktop test -s /home/desktop/.local/state/remote-control/remote-control.log'
check "engineering tools answer" as_user 'git --version && gh --version && python3 -m venv /tmp/venv && uv --version && node --version &&
  npm --version && go version && kubectl version --client && helm version --short && terraform version &&
  ansible --version >/dev/null && jq --version && yq --version && ffmpeg -version >/dev/null && asciinema --version'
check "kubectl has no cluster access by itself" as_user '! test -e ~/.kube/config'
# VS Code's window, on the session's own display. Electron's sandbox needs user namespaces, which the runtime's default
# seccomp profile may refuse; it is not turned off here (no --no-sandbox), so a refusal is reported, not hidden.
if [[ -n "$display" ]]; then
  docker exec -d -u desktop -e HOME=/home/desktop -e DISPLAY="$display" desktop code --new-window
  sleep 20
  if in_desktop 'pgrep -u desktop -f "/usr/share/code/code" >/dev/null'; then
    pass "VS Code's window starts in the RDP session, sandbox on"
  else
    echo "::warning::VS Code's window did not stay up in the session with its sandbox on (see the log below). The chart's seccomp profile (RuntimeDefault) is the likely reason; the owner decides (docs/contabo-worker-4-desktop.md, Known limitations)."
    echo "- warning: VS Code's window did not start with its sandbox on" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    as_user "DISPLAY=$display timeout 20 code --verbose --new-window 2>&1 | tail -n 20" || true
  fi
fi

# The client goes away: the session stays. A new client, of another size, gets the same session.
disconnect
check "the session outlives the client's disconnect" in_desktop 'pgrep -u desktop -x xfce4-session >/dev/null'
connect "$password1" 1024x768
sleep 20
check "reconnecting returns to the same session" test "$(xorg_pid)" = "$first_xorg"
check "still one session" test "$(sessions)" = 1
disconnect

# A wrong password: no new session, and sesman logs the refusal.
connect "wrong-$password1" 1280x800
sleep 20
check "a wrong password opens no session" test "$(sessions)" = 1
check "sesman logs the failed login" in_desktop 'grep -qiE "pam_authenticate failed|authentication fail|login failed" /var/log/xrdp-sesman.log'
disconnect

# Persistence: a file, the certificate and a deleted shortcut survive a new container on the same volume.
fingerprint="$(in_desktop 'openssl x509 -in /var/lib/desktop/tls/cert.pem -noout -fingerprint -sha256')"
as_user 'echo kept > ~/Documents/kept.txt && rm -f ~/Desktop/firefox.desktop'
docker rm -f desktop >/dev/null
start
check "files survive a new container" as_user 'test "$(cat ~/Documents/kept.txt)" = kept && test "$(stat -c %U ~/Documents/kept.txt)" = desktop'
check "the TLS certificate survives a new container" test "$(in_desktop 'openssl x509 -in /var/lib/desktop/tls/cert.pem -noout -fingerprint -sha256')" = "$fingerprint"
check "a shortcut the user deleted stays deleted" as_user '! test -e ~/Desktop/firefox.desktop && test -e ~/Desktop/code.desktop'
check "Claude Code survives a new container and is not reinstalled" bash -c '
  docker exec -u desktop -e HOME=/home/desktop desktop bash -lc "claude --version" &&
  docker logs desktop 2>&1 | grep -qF "Claude Code: already in /home/desktop/.local/bin"'

# Rotation: a new password in the file, a restart (as rotate-password does); the old one no longer logs in.
password2="$(new_password)"
echo "::add-mask::$password2"
(umask 077; printf '%s' "$password2" > "$work/secret/password")
docker restart desktop >/dev/null
ready
connect "$password1" 1280x800
sleep 20
check "the old password is refused after rotation" test "$(sessions)" = 0
disconnect
connect "$password2" 1280x800
if wait_for_session; then pass "the new password logs in after rotation"; else fail "the new password does not log in"; fi
disconnect

if docker logs desktop 2>&1 | grep -qF -e "$password1" -e "$password2"; then fail "a password reached the container's log"; else
  pass "no password in the container's log"; fi

echo "$failures failed"
(( failures == 0 ))
