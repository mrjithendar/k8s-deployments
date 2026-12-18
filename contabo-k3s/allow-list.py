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

Direct RDP has one explicit off switch, in the file only: "rdp": "disabled" (the string in place of the list). The
RDP list is resolved in one step that says where it came from, for the fast update and the infrastructure apply alike:

    python3 allow-list.py rdp-access "$RDP_SECRET" "$(... admin ...)"   -> {"mode": ..., "cidrs": [...]}

    mode "disabled"  the file says "rdp": "disabled": revoke direct RDP (cidrs is [])
         "file"      the file's "rdp" entries
         "secret"    the file's "rdp" is empty: secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS
         "admin"     both are empty: the IPv4 entries of the admin list (/16 or narrower), a fallback
         "none"      nothing at all: missing configuration, which is not a decision to revoke (cidrs is [])

An empty "rdp" list is never a revocation: it falls back to the secret, then to the admin list. contabo-k3s/rdp-access.sh
puts the mode on the gateway and checks that it took.
"""
import ipaddress
import json
import re
import sys
from pathlib import Path

FILE = Path(__file__).resolve().parent / 'ip-allow-list.json'
EXAMPLES = [ipaddress.ip_network(n) for n in ('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')]
# The file's "rdp" value that turns direct RDP off (and revokes what was allowed), in place of the list.
RDP_DISABLED = 'disabled'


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


def from_file(key, disabled_ok=False):
    """The file's list for key ("admin" or "rdp"), checked; [] when the file or the list is missing or empty.

    With disabled_ok, "rdp": "disabled" gives RDP_DISABLED; without, it stops the run, so that no caller reads the
    switch as an empty list (which would fall back to the secret or the admin list instead of revoking)."""
    if not FILE.exists():
        return []
    name = f'contabo-k3s/{FILE.name} "{key}"'
    try:
        data = json.loads(FILE.read_text())
    except ValueError:
        fail(f'contabo-k3s/{FILE.name} is not valid JSON; it should look like {{"admin": ["203.0.113.4/32"], "rdp": []}}')
    if isinstance(data, dict) and key == 'rdp' and data.get(key) == RDP_DISABLED:
        if not disabled_ok:
            fail(f'{name} is "{RDP_DISABLED}": read it with allow-list.py rdp-access, which revokes direct RDP')
        return RDP_DISABLED
    if not isinstance(data, dict) or not isinstance(data.get(key, []), list):
        fail(f'{name} must be a JSON list, like {{"admin": ["203.0.113.4/32"], "rdp": []}}'
             + (f', or "{RDP_DISABLED}" to turn direct RDP off' if key == 'rdp' else ''))
    networks = parse(name, json.dumps(data.get(key, [])))
    if any(ipaddress.ip_network(n).overlaps(e) for n in networks for e in EXAMPLES
           if ipaddress.ip_network(n).version == 4):
        fail(f'{name} holds an example address (192.0.2.x, 198.51.100.x or 203.0.113.x). Put your own public '
             'addresses in it, or leave the list empty to use the secret')
    return networks


def rdp_secret(text):
    """Secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS, checked; [] when unset."""
    secret = parse('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS', text)
    if any(ipaddress.ip_network(n).overlaps(e) for n in secret for e in EXAMPLES
           if ipaddress.ip_network(n).version == 4):
        fail('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS holds an example address (192.0.2.x, 198.51.100.x or '
             '203.0.113.x). Put your own public addresses in it, or delete it to use ADMIN_CIDRS')
    return secret


def admin_fallback(admin_json):
    """The IPv4 entries of the admin list that the desktop accepts (/16 or narrower)."""
    return [n for n in json.loads(admin_json)
            if ipaddress.ip_network(n).version == 4 and ipaddress.ip_network(n).prefixlen >= 16]


def rdp_access(secret_text, admin_json):
    """(mode, cidrs): where the RDP list comes from, in order. See the module's docstring for the modes."""
    listed = from_file('rdp', disabled_ok=True)
    if listed == RDP_DISABLED:
        return 'disabled', []
    if listed:
        return 'file', listed
    secret = rdp_secret(secret_text)
    if secret:
        return 'secret', secret
    fallback = admin_fallback(admin_json)
    if fallback:
        return 'admin', fallback
    return 'none', []


RDP_SOURCES = {
    'disabled': f'turned off: contabo-k3s/{FILE.name} has "rdp": "{RDP_DISABLED}"',
    'file': f'from contabo-k3s/{FILE.name} "rdp"',
    'secret': f'from secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS (contabo-k3s/{FILE.name} "rdp" is empty)',
    'admin': f'from the admin list, as a fallback (contabo-k3s/{FILE.name} "rdp" and secret '
             'UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS are empty)',
    'none': f'missing: contabo-k3s/{FILE.name} "rdp", secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS and the admin list give '
            f'no address, and nothing says "{RDP_DISABLED}"',
}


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
        print(json.dumps(rdp_secret(argv[1]) or admin_fallback(argv[2])))
    elif len(argv) == 3 and argv[0] == 'rdp-access':
        mode, networks = rdp_access(argv[1], argv[2])
        print(f'rdp list: {RDP_SOURCES[mode]} ({len(networks)} entries)', file=sys.stderr)
        print(json.dumps({'mode': mode, 'cidrs': networks}))
    else:
        fail('usage: allow-list.py admin [--csv] <list> | rdp <secret> <admin JSON list> | file admin|rdp <secret> | '
             'rdp-access <secret> <admin JSON list>')


if __name__ == '__main__':
    main(sys.argv[1:])
