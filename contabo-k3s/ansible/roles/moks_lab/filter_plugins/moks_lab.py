"""Filters of role moks_lab."""
import ipaddress

try:
    from ansible.errors import AnsibleFilterError
except ImportError:  # the unit tests run without Ansible
    AnsibleFilterError = ValueError

# The widest network a source may be: a handful of machines, never the internet.
MIN_PREFIX = {4: 24, 6: 56}


def moks_lab_sources(text):
    """MOKS_LAB_ALLOWED_FROM ("a, b/32, ...") as a sorted list of addresses or networks for sshd's from= option.

    Refuses an empty list, anything that is not an address or network, and networks wider than MIN_PREFIX."""
    entries = [e.strip() for e in str(text or '').replace('\n', ',').split(',') if e.strip()]
    if not entries:
        raise AnsibleFilterError('MOKS_LAB_ALLOWED_FROM is empty: the key must be limited to the k3s nodes')
    out = set()
    for entry in entries:
        try:
            net = ipaddress.ip_network(entry, strict=True)
        except ValueError:
            raise AnsibleFilterError('MOKS_LAB_ALLOWED_FROM holds something that is not an address or network')
        if net.prefixlen < MIN_PREFIX[net.version]:
            raise AnsibleFilterError('MOKS_LAB_ALLOWED_FROM holds a network wider than /%d (IPv%d)'
                                     % (MIN_PREFIX[net.version], net.version))
        out.add(str(net.network_address) if net.num_addresses == 1 else str(net))
    return sorted(out, key=lambda e: (ipaddress.ip_network(e).version, ipaddress.ip_network(e)))


def moks_lab_key(text):
    """The key line from MOKS_LAB_SSH_PUBLIC_KEY, as "type base64": no options, one line, a known key type."""
    parts = str(text or '').strip().split()
    if (len(parts) < 2 or '\n' in str(text).strip()
            or parts[0] not in ('ssh-ed25519', 'ecdsa-sha2-nistp256', 'ecdsa-sha2-nistp384', 'ecdsa-sha2-nistp521',
                                'ssh-rsa', 'sk-ssh-ed25519@openssh.com')
            or not parts[1].startswith('AAAA')):
        raise AnsibleFilterError('MOKS_LAB_SSH_PUBLIC_KEY is not one SSH public key line (ssh-keygen -y -f <key>)')
    return parts[0] + ' ' + parts[1]


class FilterModule:
    def filters(self):
        return {'moks_lab_sources': moks_lab_sources, 'moks_lab_key': moks_lab_key}
