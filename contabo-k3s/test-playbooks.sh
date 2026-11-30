#!/usr/bin/env bash
# CI only (.github/workflows/check-contabo-k3s.yml): installs ansible/requirements.yml, syntax-checks the playbooks and
# runs prepare.yml for real against THIS machine's firewall and SSH settings, with made-up other nodes, to check
# which rules it adds and deletes. Needs a throwaway Ubuntu machine with passwordless sudo.
set -euo pipefail
[[ "${CI:-}" == true ]] || { echo "This rewrites the machine's firewall: run it in CI only." >&2; exit 1; }
cd "$(dirname -- "${BASH_SOURCE[0]}")/ansible"
work="$(mktemp -d)"

ansible-galaxy collection install -r requirements.yml

# inventory <agent address>...: this machine is the server (192.0.2.1), the agents only exist as addresses.
inventory() {
  {
    echo 'all:'
    echo '  children:'
    echo '    k3s_cluster:'
    echo '      children:'
    echo '        server:'
    echo '          hosts:'
    echo '            this: { ansible_connection: local, ansible_host: 192.0.2.1, ansible_python_interpreter: /usr/bin/python3 }'
    echo '        agent:'
    echo '          hosts:'
    local n=0 ip
    for ip in "$@"; do n=$((n + 1)); echo "            worker-$n: { ansible_host: $ip }"; done
  } > "$work/hosts.yml"
}

inventory 192.0.2.2 192.0.2.3
ansible-playbook -i "$work/hosts.yml" --syntax-check prepare.yml drain-removed.yml verify.yml k3s.orchestration.site

prepare() { ansible-playbook -i "$work/hosts.yml" --limit this prepare.yml; }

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
ADMIN_CIDRS='192.0.2.10/32, 198.51.100.7/24' prepare
expect 'first run' "${nodes[@]}" 'allow from 192.0.2.3' 'allow 22/tcp' \
  'allow from 192.0.2.10 to any port 6443 proto tcp' 'allow from 198.51.100.0/24 to any port 6443 proto tcp'

# A worker removed, the administrator moved, an open API rule left by something else, and a rule added by hand.
inventory 192.0.2.2
sudo ufw allow 6443/tcp >/dev/null
sudo ufw allow 9999/tcp >/dev/null
ADMIN_CIDRS='203.0.113.7' prepare
expect 'worker removed, new administrator' "${nodes[@]}" 'allow 22/tcp' 'allow 9999/tcp' \
  'allow from 203.0.113.7 to any port 6443 proto tcp'

ADMIN_CIDRS='' prepare
expect 'no ADMIN_CIDRS' "${nodes[@]}" 'allow 22/tcp' 'allow 9999/tcp' 'allow 6443/tcp'

sudo /usr/sbin/sshd -T | grep -qx 'passwordauthentication no' || { echo "SSH still allows passwords." >&2; exit 1; }
echo "Playbooks OK."
