#!/usr/bin/env bash
# CI (.github/workflows/check-oci-k3s.yml) and local: syntax-checks the playbooks of ansible/ and renders the WireGuard
# configuration of a Contabo node and an OCI node for a made-up inventory, then checks what they say. Touches no
# server. Needs ansible-playbook with Python netaddr and the collections of ../contabo-k3s/ansible/requirements.yml
# (pass --install to install them).
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/ansible"
[[ "${1:-}" != --install ]] || ansible-galaxy collection install -r ../../contabo-k3s/ansible/requirements.yml
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat > "$work/hosts.yml" <<'HOSTS'
all:
  children:
    k3s_cluster:
      children:
        server:
          hosts:
            master-1: { ansible_host: 192.0.2.10, private_ip: 10.0.0.10 }
        agent:
          hosts:
            worker-1: { ansible_host: 192.0.2.11, private_ip: 10.0.0.11 }
            oci-1:
              ansible_host: 198.51.100.7
              wireguard_ip: 10.200.0.1
              wireguard_cidr: 10.200.0.0/24
              wireguard_port: "51871"
              data_device: /dev/oracleoci/oraclevdb
    oci:
      hosts:
        oci-1:
HOSTS

ansible-playbook -i "$work/hosts.yml" --syntax-check \
  prepare-oci.yml wireguard.yml claude-remote-control.yml verify-oci.yml

# The templates as wireguard.yml and claude-remote-control.yml fill them, with made-up public keys.
cat > "$work/render.yml" <<RENDER
- name: Render
  hosts: k3s_cluster
  gather_facts: false
  connection: local
  vars_files:
    - $PWD/vars/wireguard.yml
  vars:
    is_oci: "{{ inventory_hostname in wg_oci_hosts }}"
    claude_user: claude
    claude_home: /home/claude
  tasks:
    - name: Made-up public key (wireguard.yml registers the real one)
      ansible.builtin.set_fact:
        public_key: { stdout: "KEY-{{ inventory_hostname }}" }
    - name: WireGuard
      ansible.builtin.template:
        src: $PWD/templates/wg-k3s.conf.j2
        dest: $work/{{ inventory_hostname }}.conf
        mode: "0600"
    - name: Claude
      ansible.builtin.template:
        src: $PWD/templates/claude-remote-control.service.j2
        dest: $work/{{ inventory_hostname }}.service
        mode: "0644"
      when: is_oci
RENDER
ansible-playbook -i "$work/hosts.yml" "$work/render.yml" >/dev/null

check() { # file, line that must be there
  grep -qxF -- "$2" "$work/$1" || { echo "$1 lacks: $2" >&2; cat "$work/$1" >&2; exit 1; }
}
refuse() { # file, text that must not be there
  ! grep -qF -- "$2" "$work/$1" || { echo "$1 has: $2" >&2; cat "$work/$1" >&2; exit 1; }
}
check oci-1.conf 'Address = 10.200.0.1/24'
check oci-1.conf 'ListenPort = 51871'
check oci-1.conf 'PostUp = wg set %i private-key /etc/wireguard/%i.key'
check oci-1.conf 'AllowedIPs = 10.0.0.10/32'
check oci-1.conf 'AllowedIPs = 10.0.0.11/32'
check oci-1.conf 'Endpoint = 192.0.2.11:51871'
check oci-1.conf 'PublicKey = KEY-master-1'
refuse oci-1.conf 'KEY-oci-1'
refuse oci-1.conf 'Table = off'
check worker-1.conf 'Table = off'
check worker-1.conf 'PostUp = ip route replace 10.200.0.0/24 dev %i src 10.0.0.11'
check worker-1.conf 'AllowedIPs = 10.200.0.1/32'
check worker-1.conf 'Endpoint = 198.51.100.7:51871'
check worker-1.conf 'PublicKey = KEY-oci-1'
refuse worker-1.conf 'Address'
refuse worker-1.conf 'KEY-master-1'
check oci-1.service 'User=claude'
check oci-1.service 'ExecStart=/usr/bin/script -qfec "/home/claude/.local/bin/claude remote-control --name oci-1" /dev/null'
check oci-1.service 'Restart=always'
[[ "$(grep -c '^\[Peer\]' "$work/oci-1.conf")" == 2 && "$(grep -c '^\[Peer\]' "$work/worker-1.conf")" == 1 ]] \
  || { echo "Wrong number of peers." >&2; exit 1; }
echo "Playbooks and templates OK."
