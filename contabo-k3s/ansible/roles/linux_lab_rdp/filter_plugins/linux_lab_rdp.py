"""Filters of the linux_lab_rdp role: the RDP allow-list, checked before anything on the machine changes."""
import ipaddress
import re


def rdp_allow_list(text, min_prefix=16, max_entries=200):
    """The allow-list file (linux-lab/rdp-allowed-ips.txt) as sorted, merged IPv4 networks ("203.0.113.7/32",
    "198.51.100.0/24"). Commas, spaces or new lines separate entries, and text after # on a line is a comment. Raises ValueError, naming the entry only by its position (the list holds
    people's home addresses and the logs are public), for anything that is not an IPv4 address or network, for a
    network wider than /min_prefix, for 0.0.0.0 and loopback, and for more than max_entries entries."""
    text = '\n'.join(line.split('#', 1)[0] for line in (text or '').splitlines())
    entries = [item for item in re.split(r'[\s,]+', text.strip()) if item]
    if len(entries) > int(max_entries):
        raise ValueError(f'{len(entries)} entries; at most {max_entries}')
    networks = set()
    for position, item in enumerate(entries, start=1):
        try:
            network = ipaddress.ip_network(item, strict=False)
        except ValueError:
            raise ValueError(f'entry {position} is not an IPv4 address or network') from None
        if network.version != 4:
            raise ValueError(f'entry {position} is IPv6; RDP listens on IPv4 only (curl -4 ifconfig.me)')
        if network.prefixlen < int(min_prefix):
            raise ValueError(f'entry {position} is wider than /{min_prefix}')
        if network.network_address.is_unspecified or network.network_address.is_loopback:
            raise ValueError(f'entry {position} is not a usable address')
        networks.add(network)
    # Overlapping or adjacent networks merged: nftables refuses overlapping intervals.
    return sorted(str(n) for n in ipaddress.collapse_addresses(networks))


def rdp_allow_check(text, min_prefix=16, max_entries=200):
    """rdp_allow_list for a playbook: {'ok', 'networks', 'error'}, never an exception (whose message Ansible would
    print with the template around it)."""
    try:
        return {'ok': True, 'networks': rdp_allow_list(text, min_prefix, max_entries), 'error': ''}
    except ValueError as error:
        return {'ok': False, 'networks': [], 'error': str(error)}


class FilterModule:
    def filters(self):
        return {'rdp_allow_list': rdp_allow_list, 'rdp_allow_check': rdp_allow_check}
