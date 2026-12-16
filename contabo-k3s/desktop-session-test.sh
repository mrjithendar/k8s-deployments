#!/usr/bin/env bash
# A real graphical login on the desktop of worker-3 or linux-lab, from the machine running it (a GitHub runner, by
# .github/workflows/contabo-worker-desktop.yml or linux-lab-desktop.yml): a service that runs proves a listener, not
# a working desktop.
#
#   desktop-session-test.sh <node address> <report file>
#
# 1. Creates a throwaway user on the node (rdp-check-<random>, in the RDP group, no SSH key, no sudo) with a random
#    password made here; only its hash goes to the node, and the password is masked in the log.
# 2. Opens an SSH tunnel as root to 127.0.0.1:3389 on the node (RDP never listens anywhere else).
# 3. Signs in with FreeRDP under a virtual X server, and waits for that user's gnome-shell on the node.
# 4. Disconnects, checks the session keeps running, reconnects and checks it got the same session back.
# 5. Always: ends the user's session and deletes the user and its home.
# Needs: ssh with the key in ANSIBLE_PRIVATE_KEY_FILE (or ~/.ssh/k3s), sudo apt-get (installs xvfb and FreeRDP).
set -euo pipefail
node="${1:?node address}"
report="${2:?report file}"
key="${ANSIBLE_PRIVATE_KEY_FILE:-$HOME/.ssh/k3s}"
group="${DESKTOP_RDP_GROUP:-rdp-users}"
port="${DESKTOP_RDP_PORT:-3389}"
local_port=13389
user="rdp-check-$(openssl rand -hex 3)"
password="$(openssl rand -base64 18 | tr -d '/+=')"
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$password"
hash="$(openssl passwd -6 -stdin <<<"$password")"
ssh_opts=(-i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20
          -o ControlMaster=no -o ControlPath=none)
# Commands are built here on purpose (user name and group are known locally).
# shellcheck disable=SC2029
on_node() { ssh "${ssh_opts[@]}" "root@$node" "$@"; }
result=failed
detail=""
tunnel=""
client=""

finish() {
  [[ -n "$client" ]] && kill "$client" 2>/dev/null || true
  [[ -n "$tunnel" ]] && kill "$tunnel" 2>/dev/null || true
  on_node "loginctl terminate-user $user 2>/dev/null; sleep 2; pkill -KILL -u $user 2>/dev/null; userdel -r $user 2>/dev/null; true" \
    || echo "Could not remove $user from the node: remove it by hand (userdel -r $user)." >&2
  printf '| Graphical RDP login (throwaway user, through an SSH tunnel) | %s | %s |\n' \
    "$([[ "$result" == ok ]] && echo ok || echo '**failed**')" "$detail" >> "$report"
}
trap finish EXIT

# The runner's package lists can be older than its mirror, which then answers 404 for a package it has replaced.
sudo apt-get update -qq >/dev/null
sudo apt-get install -y -qq xvfb freerdp2-x11 >/dev/null

# The hash goes over SSH's stdin, never on a command line.
on_node "useradd --create-home --shell /bin/bash --groups $group $user && chpasswd -e" <<<"$user:$hash"

ssh "${ssh_opts[@]}" -N -L "127.0.0.1:$local_port:127.0.0.1:$port" "root@$node" &
tunnel=$!
tunnel_up=false
for _ in $(seq 20); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$local_port") 2>/dev/null; then tunnel_up=true; break; fi
  sleep 1
done
if [[ "$tunnel_up" != true ]]; then
  detail="the SSH tunnel to RDP on the node did not open within 20 s"
  exit 1
fi

connect() {
  xvfb-run -a -s '-screen 0 1280x800x24' \
    xfreerdp /v:"127.0.0.1:$local_port" /u:"$user" /p:"$password" /cert:ignore /size:1280x800 +clipboard \
      /log-level:ERROR >/dev/null 2>&1 &
  client=$!
}
# 0 once the user's GNOME Shell runs on the node, within $1 seconds.
wait_for_shell() {
  for _ in $(seq "$1"); do
    on_node "pgrep -u $user -x gnome-shell >/dev/null" && return 0
    sleep 1
  done
  return 1
}
displays() { on_node "pgrep -u $user -f 'Xorg :[0-9]+' | wc -l"; }

# xrdp-sesman refuses a new session once MaxSessions are running (the owner's own sessions count): say so, rather
# than a bare timeout.
capacity() {
  on_node "max=\$(awk -F= '/^[[:space:]]*MaxSessions[[:space:]]*=/ { gsub(/[[:space:]]/, \"\", \$2); print \$2 }' /etc/xrdp/sesman.ini);
    echo \"\$(pgrep -c -f 'Xorg :[0-9]+' || true) of \${max:-?}\""
}

connect
if ! wait_for_shell 90; then
  detail="no GNOME Shell for the user within 90 s (xrdp sessions running: $(capacity || echo '?')); see xrdp-sesman's log on the node"
  exit 1
fi
first_displays="$(displays)"
# A session is one X server: none means the shell is not from an RDP session, more means a second one was started.
if [[ "$first_displays" != 1 ]]; then
  detail="the RDP session has $first_displays X servers, not 1"
  exit 1
fi

# Disconnect: the session must keep running.
kill "$client"; wait "$client" 2>/dev/null || true; client=""
pkill -f "xfreerdp /v:127.0.0.1:$local_port" || true
sleep 8
if ! on_node "pgrep -u $user -x gnome-shell >/dev/null"; then
  detail="GNOME Shell started, but the session ended when the client disconnected"
  exit 1
fi

# Reconnect: the same session (one X server for the user), still running.
connect
sleep 20
if [[ "$(displays)" != 1 ]] || ! wait_for_shell 10; then
  detail="reconnecting did not return to the running session"
  exit 1
fi
result=ok
detail="GNOME Shell started, kept running while disconnected, and the same session came back on reconnect"
echo "$detail"
