#!/usr/bin/env python3
"""Secret ADMIN_CIDRS as the JSON list of CIDRs that Terraform takes (var.postgres_allowed_ips, var.redis_allowed_ips).

ADMIN_CIDRS is written by hand (contabo-k3s/README.md: "Your address, e.g. 203.0.113.4/32 (comma separated)"), and the
cluster side (ansible, ufw) accepts a bare address. Terraform does not: its validation wants a prefix on every entry
("Each entry must be a CIDR"), so a bare address stopped the infrastructure job after the cluster had already been set
up (Create Contabo k3s, 2026-12-17). This script reads the same value the way a person writes it and settles it here,
before anything runs:

  - entries are separated by commas, spaces or new lines; quotes and [ ] around them (a JSON list pasted in) are
    dropped;
  - a bare address gets its single-host prefix: /32 for IPv4, /128 for IPv6;
  - an entry with a prefix is kept as written (Terraform's cidrhost and ufw both accept host bits);
  - anything else stops the run with its position in the list and what is wrong, never its value (the list is personal
    and the workflow's logs are public).

    ADMIN_CIDRS='203.0.113.4, 2001:db8::1' admin-cidrs.py      # ["203.0.113.4/32","2001:db8::1/128"]

Exit status: 0 the list on stdout; 1 an entry is not an address or CIDR, or the list is empty (a ::error:: line on
stdout says which, for the workflow to print).
"""
import ipaddress
import json
import os
import re
import sys


def entries(raw):
    """The entries of ADMIN_CIDRS as written: split on commas and white space, quotes and brackets dropped."""
    return [e for e in (p.strip('"\'[]') for p in re.split(r'[,\s]+', raw or '')) if e]


def problem(entry):
    """Why an entry is not usable, in words that do not repeat it; None when it is an address or a CIDR."""
    try:
        ipaddress.ip_network(entry, strict=False)
        return None
    except ValueError:
        pass
    if '/' in entry:
        address = entry.partition('/')[0]
        try:
            ipaddress.ip_address(address)
        except ValueError:
            return 'the part before / is not an IP address'
        return 'the prefix after / is not a number in range (0-32 for IPv4, 0-128 for IPv6)'
    if re.search(r'[g-zG-Z]', entry):
        return 'it holds letters, like a host name or a word; write the address itself'
    return 'it is not an IPv4 or IPv6 address'


def normalise(entry):
    """A bare address with its single-host prefix; an entry with a prefix as written."""
    if '/' in entry:
        return entry
    address = ipaddress.ip_address(entry)
    return f'{entry}/{address.max_prefixlen}'


def main(raw):
    found = entries(raw)
    if not found:
        print('::error::Secret ADMIN_CIDRS has no entries: set it to your address, e.g. 203.0.113.4/32 (comma separated)')
        return 1
    bad = [(i, why) for i, e in enumerate(found, 1) if (why := problem(e))]
    for i, why in bad:
        print(f'::error::Secret ADMIN_CIDRS, entry {i} of {len(found)}: {why}. '
              'Write each entry as an address or a CIDR, e.g. 203.0.113.4/32, separated by commas')
    if bad:
        return 1
    print(json.dumps([normalise(e) for e in found], separators=(',', ':')))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else os.environ.get('ADMIN_CIDRS', '')))
