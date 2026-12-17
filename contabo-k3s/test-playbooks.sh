#!/usr/bin/env bash
# CI only (.github/workflows/check-contabo-k3s.yml): installs ansible/requirements.yml, syntax-checks the playbooks and
# runs prepare.yml, load-balancer.yml, edge.yml, flannel-backend.yml, api-tunnel.yml, admission-guard.yml and
# server-ready.yml for real against THIS machine (firewall, SSH settings, HAProxy, flannel's interface, the SSH tunnel
# user, a stand-in k3s), with made-up other servers, to check which rules they add and delete, what HAProxy sends, when
# k3s is stopped, what user kube-tunnel can reach and when a k3s restart is refused. Needs a throwaway Ubuntu machine
# with passwordless sudo.
set -euo pipefail
[[ "${CI:-}" == true ]] || { echo "This rewrites the machine's firewall: run it in CI only." >&2; exit 1; }
cd "$(dirname -- "${BASH_SOURCE[0]}")/ansible"
work="$(mktemp -d)"

ansible-galaxy collection install -r requirements.yml

# inventory server|lb|agent <agent address>...: this machine (192.0.2.1) is the k3s server, the HAProxy server or a
# worker; the other agents only exist as addresses.
inventory() {
  local role="$1" n=0 ip
  shift
  local this='this: { ansible_connection: local, ansible_host: 192.0.2.1, ansible_python_interpreter: /usr/bin/python3 }'
  {
    echo 'all:'
    echo '  children:'
    if [[ "$role" == lb ]]; then
      echo '    lb:'
      echo '      hosts:'
      echo "        $this"
    fi
    echo '    k3s_cluster:'
    echo '      children:'
    echo '        server:'
    echo '          hosts:'
    if [[ "$role" == server ]]; then echo "            $this"; else echo '            master-1: { ansible_host: 192.0.2.9 }'; fi
    echo '        agent:'
    echo '          hosts:'
    if [[ "$role" == agent ]]; then echo "            $this"; fi
    for ip in "$@"; do n=$((n + 1)); echo "            worker-$n: { ansible_host: $ip }"; done
  } > "$work/hosts.yml"
}

inventory server 192.0.2.2 192.0.2.3
ansible-playbook -i "$work/hosts.yml" --syntax-check \
  prepare.yml drain-removed.yml load-balancer.yml edge.yml private-network.yml flannel-backend.yml k3s-rejoin.yml \
  verify.yml api-tunnel.yml admission-guard.yml server-ready.yml desktop.yml k3s.orchestration.site

play() { ansible-playbook -i "$work/hosts.yml" --limit this "$@"; }

expect() {
  echo "--- rules: $1"
  diff <(printf '%s\n' "${@:2}" | sort) <(sudo ufw show added | sed -n 's/^ufw //p' | sort) \
    || { echo "Firewall rules differ ($1): < wanted, > found" >&2; exit 1; }
}

sudo apt-get update -qq
sudo apt-get install -y -qq ufw openssh-server >/dev/null
sudo ufw --force reset >/dev/null

nodes=('allow from 192.0.2.1' 'allow from 192.0.2.2' 'allow from 10.42.0.0/16' 'allow from 10.43.0.0/16')

# A /32 and a range that is not on its network address: ufw rewrites both, and neither may be deleted again.
ADMIN_CIDRS='192.0.2.10/32, 198.51.100.7/24' play prepare.yml
expect 'first run' "${nodes[@]}" 'allow from 192.0.2.3' 'allow 22/tcp' \
  'allow from 192.0.2.10 to any port 6443 proto tcp' 'allow from 198.51.100.0/24 to any port 6443 proto tcp'

# A worker removed, the administrator moved, an open API rule left by something else, and a rule added by hand.
inventory server 192.0.2.2
sudo ufw allow 6443/tcp >/dev/null
sudo ufw allow 9999/tcp >/dev/null
ADMIN_CIDRS='203.0.113.7' play prepare.yml
expect 'worker removed, new administrator' "${nodes[@]}" 'allow 22/tcp' 'allow 9999/tcp' \
  'allow from 203.0.113.7 to any port 6443 proto tcp'

ADMIN_CIDRS='' play prepare.yml
expect 'no ADMIN_CIDRS' "${nodes[@]}" 'allow 22/tcp' 'allow 9999/tcp' 'allow 6443/tcp'

sudo /usr/sbin/sshd -T | grep -qx 'passwordauthentication no' || { echo "SSH still allows passwords." >&2; exit 1; }
for key in all default; do
  [[ "$(sysctl -n "net.ipv6.conf.$key.disable_ipv6")" == 1 ]] || { echo "IPv6 is still on ($key) on a k3s node." >&2; exit 1; }
done
grep -qx 'net.ipv6.conf.all.disable_ipv6=1' /etc/sysctl.d/90-node-ipv6.conf || { echo "The IPv6 setting is not kept across reboots." >&2; exit 1; }
grep -qx 'IPV6=no' /etc/default/ufw || { echo "ufw still manages IPv6 on a node with IPv6 off." >&2; exit 1; }
sudo ufw status verbose >/dev/null || { echo "ufw status fails on a k3s node." >&2; exit 1; }
clamps() { sudo iptables -t mangle -S POSTROUTING | grep -c -e '--comment node-mss-clamp' || true; }
sudo iptables -t mangle -S POSTROUTING | grep -q -e '--set-mss 1360' || { echo "No MSS clamp on a k3s node." >&2; exit 1; }
systemctl is-enabled --quiet node-mss-clamp || { echo "The MSS clamp is not kept across reboots." >&2; exit 1; }
ADMIN_CIDRS='' play prepare.yml -e node_tcp_mss=1300
[[ "$(clamps)" == 1 ]] && sudo iptables -t mangle -S POSTROUTING | grep -q -e '--set-mss 1300' \
  || { echo "A new node_tcp_mss did not replace the old clamp." >&2; exit 1; }
ADMIN_CIDRS='' play prepare.yml -e node_tcp_mss=
[[ "$(clamps)" == 0 ]] || { echo "An empty node_tcp_mss left the clamp on." >&2; exit 1; }
ADMIN_CIDRS='' play prepare.yml | tee "$work/prepare.log"
# An enabled firewall that already denies incoming traffic is not enabled (reloaded) again.
grep -A1 -F 'TASK [Deny other incoming traffic and enable the firewall]' "$work/prepare.log" | grep -qF 'skipping: [this]' \
  || { echo "prepare.yml reloaded a firewall that was already on." >&2; exit 1; }
# kube-router's restore emptied ufw's own chain while the INPUT policy stayed DROP: ufw-guarded loads it again.
user_rules() { sudo iptables -S ufw-user-input | grep -c '^-A ' || true; }
want_rules="$(user_rules)"
[[ "$want_rules" -gt 0 ]] || { echo "ufw-user-input is empty after prepare.yml." >&2; exit 1; }
sudo iptables -F ufw-user-input
sudo /usr/local/sbin/ufw-guarded check
[[ "$(user_rules)" == "$want_rules" ]] || { echo "ufw-guarded did not load ufw's rules again." >&2; exit 1; }

# The same machine as the HAProxy server: the cluster's rules go, 80 and 443 open, HAProxy sends to both workers.
inventory lb 192.0.2.2 192.0.2.3
play prepare.yml
expect 'HAProxy server' 'allow 22/tcp' 'allow 80/tcp' 'allow 443/tcp' 'allow 9999/tcp'
play load-balancer.yml
systemctl is-active --quiet haproxy || { echo "HAProxy is not running." >&2; exit 1; }
for want in 'bind :80' 'bind :443' 'server worker-1 192.0.2.2:80' 'server worker-2 192.0.2.3:443'; do
  grep -q -- "$want" /etc/haproxy/haproxy.cfg || { echo "haproxy.cfg lacks: $want" >&2; exit 1; }
done
! grep -q send-proxy /etc/haproxy/haproxy.cfg || { echo "PROXY protocol is on by default." >&2; exit 1; }
play load-balancer.yml -e lb_send_proxy=true
[[ "$(grep -c 'send-proxy-v2' /etc/haproxy/haproxy.cfg)" == 4 ]] || { echo "lb_send_proxy did not reach every server line." >&2; exit 1; }

# Only the HAProxy server's sources may reach it once lb_allowed_cidrs is narrowed.
play prepare.yml -e '{"lb_allowed_cidrs": ["198.51.100.0/24"]}'
expect 'HAProxy server, narrowed' 'allow 22/tcp' 'allow 9999/tcp' \
  'allow from 198.51.100.0/24 to any port 80 proto tcp' 'allow from 198.51.100.0/24 to any port 443 proto tcp'
# The same machine as a worker: HAProxy on 80 and 443 sends to the gateway's NodePorts with a PROXY v2 header. A
# stand-in gateway on 31080 keeps the first bytes of each connection that sends any (health checks send none).
python3 - "$work/received" <<'GATEWAY' &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 31080)); s.listen(8); s.settimeout(120)
while True:
    conn, _ = s.accept(); conn.settimeout(2)
    try:
        data = conn.recv(64)
    except socket.timeout:
        data = b""
    conn.close()
    if data:
        open(sys.argv[1], "wb").write(data); break
GATEWAY
gateway=$!
inventory agent 192.0.2.2
play edge.yml -e private_ip=127.0.0.1
systemctl is-active --quiet haproxy || { echo "HAProxy (edge) is not running." >&2; exit 1; }
for want in 'bind :80' 'bind :443' 'bind :3389' 'server gateway 127.0.0.1:31080 send-proxy-v2' \
  'server gateway 127.0.0.1:31443 send-proxy-v2' 'server gateway 127.0.0.1:31390 send-proxy-v2'; do
  grep -q -- "$want" /etc/haproxy/haproxy.cfg || { echo "edge haproxy.cfg lacks: $want" >&2; exit 1; }
done
# The handler's reload only signals HAProxy and returns: for a moment the old process, still running
# load-balancer.yml's config (servers at 192.0.2.x that never answer), can take the request. So ask again until the
# stand-in has the first bytes, within its own 120 s. Only edge.yml's config sends anything to 127.0.0.1:31080, so the
# check below still proves the new config is the one serving.
for _ in $(seq 30); do
  [[ -s "$work/received" ]] && break
  curl -s -o /dev/null --max-time 3 -H 'Host: jithendar.com' http://127.0.0.1/ || true
  sleep 1
done
wait "$gateway" || { echo "The stand-in gateway got nothing." >&2; exit 1; }
# The PROXY protocol v2 signature: \r\n\r\n\0\r\nQUIT\n.
[[ "$(head -c 12 "$work/received" | od -An -tx1 | tr -d ' \n')" == 0d0a0d0a000d0a515549540a ]] \
  || { echo "The gateway got no PROXY v2 header: $(head -c 16 "$work/received" | od -An -c)" >&2; exit 1; }
# flannel-backend.yml on a worker that ran WireGuard: a stand-in k3s-agent service and a dummy flannel-wg interface.
printf '[Service]\nExecStart=/bin/sleep infinity\n' | sudo tee /etc/systemd/system/k3s-agent.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl start k3s-agent
sudo ip link add flannel-wg type dummy
inventory agent 192.0.2.2
# The server still asks for WireGuard: nothing changes.
play flannel-backend.yml -e extra_server_args=--flannel-backend=wireguard-native
ip link show flannel-wg >/dev/null 2>&1 || { echo "flannel-wg removed while WireGuard is still wanted." >&2; exit 1; }
systemctl is-active --quiet k3s-agent || { echo "k3s-agent stopped while WireGuard is still wanted." >&2; exit 1; }
# VXLAN now: k3s stopped, the interface gone; once more, nothing to do.
play flannel-backend.yml
! ip link show flannel-wg >/dev/null 2>&1 || { echo "flannel-wg is still there." >&2; exit 1; }
! systemctl is-active --quiet k3s-agent || { echo "k3s-agent still runs." >&2; exit 1; }
play flannel-backend.yml

# api-tunnel.yml on the control-plane node: kube-tunnel's key opens a tunnel to 127.0.0.1:6443 and nothing else. A
# stand-in API answers there, and a stand-in for anything else on 6444.
inventory server 192.0.2.2
ssh-keygen -q -t ed25519 -N '' -f "$work/tunnel"
ssh-keygen -q -t ed25519 -N '' -f "$work/tunnel-old"
key() { jq -cn --arg key "$(awk '{print $1, $2}' "$1.pub")" '{kube_tunnel_public_key: $key}'; }
! play api-tunnel.yml >/dev/null 2>&1 || { echo "api-tunnel.yml ran without a key." >&2; exit 1; }
play api-tunnel.yml -e "$(key "$work/tunnel-old")"
play api-tunnel.yml -e "$(key "$work/tunnel")"
servers=()
for port in 6443 6444; do
  mkdir -p "$work/www-$port"; echo "port $port" > "$work/www-$port/index.html"
  python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www-$port" >/dev/null 2>&1 &
  servers+=($!)
done
for _ in $(seq 1 20); do curl -s -o /dev/null http://127.0.0.1:6444/ && break; sleep 0.5; done
get() { curl -s --max-time 5 "http://127.0.0.1:$1/" || true; }
ssh_opts=(-o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
tunnel=(-i "$work/tunnel" "${ssh_opts[@]}")
ssh "${tunnel[@]}" -f -N -o ExitOnForwardFailure=yes -L 127.0.0.1:16443:127.0.0.1:6443 kube-tunnel@127.0.0.1
[[ "$(get 16443)" == "port 6443" ]] || { echo "kube-tunnel cannot reach the API." >&2; exit 1; }
ssh "${tunnel[@]}" -f -N -L 127.0.0.1:16444:127.0.0.1:6444 kube-tunnel@127.0.0.1
[[ "$(get 16444)" != "port 6444" ]] || { echo "kube-tunnel reached another port." >&2; exit 1; }
ssh "${tunnel[@]}" -f -N -L 127.0.0.1:16445:localhost:6443 kube-tunnel@127.0.0.1
[[ "$(get 16445)" != "port 6443" ]] || { echo "kube-tunnel reached the API by another name." >&2; exit 1; }
if out="$(ssh "${tunnel[@]}" kube-tunnel@127.0.0.1 id 2>&1)" || [[ "$out" == *uid=* ]]; then
  echo "kube-tunnel ran a command: $out" >&2; exit 1
fi
# A remote forward that worked would keep ssh connected until the timeout (124).
rc=0; timeout 20 ssh "${tunnel[@]}" -N -o ExitOnForwardFailure=yes -R 127.0.0.1:16446:127.0.0.1:22 kube-tunnel@127.0.0.1 \
  2>/dev/null || rc=$?
[[ $rc -ne 0 && $rc -ne 124 ]] || { echo "kube-tunnel opened a remote forward." >&2; exit 1; }
out="$(ssh -i "$work/tunnel-old" "${ssh_opts[@]}" kube-tunnel@127.0.0.1 true 2>&1 || true)"
[[ "$out" == *"Permission denied"* ]] || { echo "The replaced key still logs in: $out" >&2; exit 1; }
# Everyone else keeps the machine's own SSH settings (root's tunnel in the workflows).
sudo /usr/sbin/sshd -T -C user=root,host=localhost,addr=127.0.0.1 | grep -qx 'allowtcpforwarding yes' \
  || { echo "root lost TCP forwarding." >&2; exit 1; }
pkill -f 'L 127.0.0.1:1644[3-5]:' || true
kill "${servers[@]}" 2>/dev/null || true

# admission-guard.yml and server-ready.yml on the control-plane node, with a stand-in k3s: it prints the policies in
# $work/policies.json (no file: the API is down) and answers /readyz while $work/ready exists.
sudo tee /usr/local/bin/k3s >/dev/null <<EOF
#!/bin/sh
case "\$*" in
  *validatingadmissionpolicies*) [ -f "$work/policies.json" ] && exec cat "$work/policies.json"
    echo "connection refused" >&2; exit 1 ;;
  *readyz*) [ -f "$work/ready" ] && echo ok && exit 0; exit 1 ;;
esac
exit 1
EOF
sudo chmod +x /usr/local/bin/k3s
inventory server 192.0.2.2
no_vap=/etc/rancher/k3s/config.yaml.d/90-no-vap.yaml
sudo mkdir -p "$(dirname "$no_vap")"
printf 'kube-apiserver-arg+:\n  - disable-admission-plugins=ValidatingAdmissionPolicy\n' | sudo tee "$no_vap" >/dev/null
policy() {   # name failurePolicy paramKind-or-empty: one policy over every resource, as Gatekeeper generated them
  jq -cn --arg name "$1" --arg fail "$2" --arg param "$3" '{metadata: {name: $name}, spec: ({failurePolicy: $fail,
    matchConstraints: {resourceRules: [{apiGroups: ["*"], apiVersions: ["*"], operations: ["CREATE", "UPDATE"],
    resources: ["*"], scope: "*"}]}} + (if $param == "" then {} else {paramKind: {apiVersion:
    "constraints.gatekeeper.sh/v1beta1", kind: $param}} end))}'
}
# The API is down: nothing checked, the emergency file stays.
play admission-guard.yml
[[ -f "$no_vap" ]] || { echo "$no_vap removed without checking the policies." >&2; exit 1; }
# Gatekeeper's policy: the run stops, the file stays.
jq -n --argjson p "$(policy gatekeeper-k8spsphostfilesystem Fail K8sPSPHostFilesystem)" '{items: [$p]}' \
  > "$work/policies.json"
out="$(play admission-guard.yml 2>&1)" && { echo "admission-guard.yml let a blocking policy through." >&2; exit 1; }
[[ "$out" == *gatekeeper-k8spsphostfilesystem* ]] || { echo "The stop does not name the policy: $out" >&2; exit 1; }
[[ -f "$no_vap" ]] || { echo "$no_vap removed while a blocking policy is there." >&2; exit 1; }
# Only policies that cannot block the start (no parameters, or Ignore): the file goes.
jq -n --argjson a "$(policy practice-sandbox-pods Fail '')" --argjson b "$(policy ignored Ignore K8sPSPHostFilesystem)" \
  '{items: [$a, $b]}' > "$work/policies.json"
play admission-guard.yml
[[ ! -f "$no_vap" ]] || { echo "$no_vap is still there." >&2; exit 1; }
# server-ready.yml: passes while /readyz answers, stops when it never does.
touch "$work/ready"
play server-ready.yml -e ready_interval=1 -e ready_tries=4 -e ready_checks=2
rm "$work/ready"
out="$(play server-ready.yml -e ready_interval=1 -e ready_tries=3 -e ready_checks=2 2>&1)" \
  && { echo "server-ready.yml passed without an API." >&2; exit 1; }
[[ "$out" == *"did not stay up"* ]] || { echo "server-ready.yml failed another way: $out" >&2; exit 1; }
sudo rm -f /usr/local/bin/k3s
echo "Playbooks OK."
