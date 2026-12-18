"""The address allow-lists, from contabo-k3s/ip-allow-list.json or the GitHub secrets, in one place.

ADMIN_CIDRS (who may reach the Kubernetes API, /postgres and /redis) and UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS (who may
reach the desktop at rdp.<domain>:3389) may be written either way:

    ["203.0.113.4/32", "198.51.100.7/32"]     a JSON list
    203.0.113.4/32, 198.51.100.7/32            comma, space or newline separated

An address without a prefix is one host (/32, or /128 for IPv6). Each entry must be written as its network
(198.51.100.0/24, not 198.51.100.7/24). Entries are never printed: these lists are personal and the run logs public.

    python3 allow-list.py admin "$ADMIN_CIDRS"                       -> JSON list ([] when unset)
    python3 allow-list.py admin --csv "$ADMIN_CIDRS"                 -> the same, comma separated (Ansible's form)
    python3 allow-list.py rdp "$RDP_SECRET" "$(... admin ...)"       -> JSON list for the desktop

rdp takes the secret when it is set, else the IPv4 entries of ADMIN_CIDRS that the desktop accepts (/16 or narrower).
The secret may not hold the documentation addresses (RFC 5737) that examples use: a list copied from an example lets
nobody in.

The file contabo-k3s/ip-allow-list.json, {"admin": [...], "rdp": [...]}, comes first. The workflows read each list as

    python3 allow-list.py file admin "$ADMIN_CIDRS"    -> the file's "admin" list as JSON when it has entries, else
    python3 allow-list.py file rdp "$RDP_SECRET"          the secret's value as it is

so an empty list in the file leaves that list to its secret. The file is in a public repository: its addresses are
public too, and stay in Git's history after they are removed. Its entries are checked like the secrets', and may not
hold the example addresses either.
"""
import ipaddress
import json
import re
import sys
from pathlib import Path

FILE = Path(__file__).resolve().parent / 'ip-allow-list.json'
EXAMPLES = [ipaddress.ip_network(n) for n in ('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')]


def fail(message):
    print(f'::error::{message}', file=sys.stderr)
    sys.exit(1)


def parse(name, text):
    text = (text or '').strip()
    if not text:
        return []
    if text.startswith('['):
        try:
            entries = json.loads(text)
        except ValueError:
            fail(f'{name} starts with [ but is not a JSON list, like ["203.0.113.4/32", "198.51.100.7/32"]')
        if not all(isinstance(e, str) for e in entries):
            fail(f'{name}: every entry of the JSON list must be a string, like "203.0.113.4/32"')
    else:
        entries = re.split(r'[,\s]+', text)
    networks = []
    for position, entry in enumerate((e.strip() for e in entries if e.strip()), start=1):
        try:
            networks.append(ipaddress.ip_network(entry, strict=True))
        except ValueError:
            fail(f'{name}: entry {position} is not an address or a network written as its network address '
                 '(like 203.0.113.4 or 203.0.113.4/32; the entry is not printed)')
    return list(dict.fromkeys(str(n) for n in networks))


def from_file(key):
    """The file's list for key ("admin" or "rdp"), checked; [] when the file or the list is missing or empty."""
    if not FILE.exists():
        return []
    name = f'contabo-k3s/{FILE.name} "{key}"'
    try:
        data = json.loads(FILE.read_text())
    except ValueError:
        fail(f'contabo-k3s/{FILE.name} is not valid JSON; it should look like {{"admin": ["203.0.113.4/32"], "rdp": []}}')
    if not isinstance(data, dict) or not isinstance(data.get(key, []), list):
        fail(f'{name} must be a JSON list, like {{"admin": ["203.0.113.4/32"], "rdp": []}}')
    networks = parse(name, json.dumps(data.get(key, [])))
    if any(ipaddress.ip_network(n).overlaps(e) for n in networks for e in EXAMPLES
           if ipaddress.ip_network(n).version == 4):
        fail(f'{name} holds an example address (192.0.2.x, 198.51.100.x or 203.0.113.x). Put your own public '
             'addresses in it, or leave the list empty to use the secret')
    return networks


def main(argv):
    if len(argv) >= 2 and argv[0] == 'admin':
        csv = argv[1] == '--csv'
        networks = parse('ADMIN_CIDRS', argv[2] if csv and len(argv) > 2 else (None if csv else argv[1]))
        print(','.join(networks) if csv else json.dumps(networks))
    elif len(argv) == 3 and argv[0] == 'file' and argv[1] in ('admin', 'rdp'):
        networks = from_file(argv[1])
        secret = 'ADMIN_CIDRS' if argv[1] == 'admin' else 'UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS'
        where = f'contabo-k3s/{FILE.name} ({len(networks)} entries)' if networks else f'secret {secret}'
        print(f'{argv[1]} list: from {where}', file=sys.stderr)
        print(json.dumps(networks) if networks else argv[2])
    elif len(argv) == 3 and argv[0] == 'rdp':
        secret = parse('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS', argv[1])
        if secret:
            if any(ipaddress.ip_network(n).overlaps(e) for n in secret for e in EXAMPLES
                   if ipaddress.ip_network(n).version == 4):
                fail('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS holds an example address (192.0.2.x, 198.51.100.x or '
                     '203.0.113.x). Put your own public addresses in it, or delete it to use ADMIN_CIDRS')
            networks = secret
        else:
            networks = [n for n in json.loads(argv[2])
                        if ipaddress.ip_network(n).version == 4 and ipaddress.ip_network(n).prefixlen >= 16]
        print(json.dumps(networks))
    else:
        fail('usage: allow-list.py admin [--csv] <list> | rdp <secret> <admin JSON list> | file admin|rdp <secret>')


if __name__ == '__main__':
    main(sys.argv[1:])
