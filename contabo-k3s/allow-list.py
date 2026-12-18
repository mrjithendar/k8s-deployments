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

RDP has three states, and each behaves differently (KAN-254):

    "rdp": ["198.51.100.7/32"]   own list          (or, the file's list empty, secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS)
    "rdp": []                    the admin list's IPv4 entries; with none there either, nothing is configured ("none")
    "rdp": "disabled"            explicit disable: nobody, whatever the secret and the admin list say

    python3 allow-list.py rdp-intent "$RDP" "$ADMIN_JSON"   -> {"mode": "list"|"admin"|"disabled"|"none", "cidrs": [...]}

"Update IP allow-list" and "Create Contabo k3s" both take the RDP list from rdp-intent, so the quick update and the next
infrastructure apply always agree. Only "disabled" revokes on the quick update: it rewrites the gateway's DENY policy
ubuntu-desktop-rdp-allowlist to close port 3389 to every address. "none" never revokes there: when the policy still
lets someone in, the run fails instead of leaving it as it is under a green tick. The infrastructure apply then removes
the RDP listener, route and policy in both cases. The policy itself is handled here, so the tests can check it:

    kubectl get ... -o json | python3 allow-list.py rdp-policy "$INTENT"           -> the policy to write back
    kubectl get ... -o json | python3 allow-list.py rdp-admitted                    -> JSON list it lets in
    kubectl get ... -o json | python3 allow-list.py rdp-verify "$INTENT" "$BEFORE"  -> exit 0, or 1 and why

rdp-verify reads the policy back from the cluster and checks what it does, not only what it says: the intent's own
addresses get through, and every address the policy let in before ("$BEFORE", from rdp-admitted) that the intent no
longer holds is turned away, as is an address that was never listed. No address is ever printed, only counts.
"""
import ipaddress
import json
import re
import sys
from pathlib import Path

FILE = Path(__file__).resolve().parent / 'ip-allow-list.json'
EXAMPLES = [ipaddress.ip_network(n) for n in ('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')]
DISABLED = 'disabled'
RDP_PORT = '3389'
# An address no list can hold (the lists refuse the example ranges), to check that strangers are turned away.
STRANGER = ipaddress.ip_address('192.0.2.1')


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
    if key == 'rdp' and isinstance(data, dict) and isinstance(data.get('rdp'), str) \
            and data['rdp'].strip().lower() == DISABLED:
        return DISABLED
    if not isinstance(data, dict) or not isinstance(data.get(key, []), list):
        fail(f'{name} must be a JSON list, like {{"admin": ["203.0.113.4/32"], "rdp": []}}'
             + ('; or "disabled" to turn direct RDP off' if key == 'rdp' else ''))
    networks = parse(name, json.dumps(data.get(key, [])))
    if any(ipaddress.ip_network(n).overlaps(e) for n in networks for e in EXAMPLES
           if ipaddress.ip_network(n).version == 4):
        fail(f'{name} holds an example address (192.0.2.x, 198.51.100.x or 203.0.113.x). Put your own public '
             'addresses in it, or leave the list empty to use the secret')
    return networks


def rdp_intent(value, admin_json):
    """What RDP should be: the file's "disabled", the own list, else the admin list's IPv4 entries, else nothing."""
    if (value or '').strip().lower() == DISABLED:
        return {'mode': DISABLED, 'cidrs': []}
    own = parse('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS', value)
    if own:
        if any(ipaddress.ip_network(n).overlaps(e) for n in own for e in EXAMPLES
               if ipaddress.ip_network(n).version == 4):
            fail('UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS holds an example address (192.0.2.x, 198.51.100.x or '
                 '203.0.113.x). Put your own public addresses in it, or delete it to use ADMIN_CIDRS')
        return {'mode': 'list', 'cidrs': own}
    fallback = [n for n in json.loads(admin_json or '[]')
                if ipaddress.ip_network(n).version == 4 and ipaddress.ip_network(n).prefixlen >= 16]
    return {'mode': 'admin', 'cidrs': fallback} if fallback else {'mode': 'none', 'cidrs': []}


def load_intent(text):
    intent = json.loads(text)
    if intent.get('mode') not in ('list', 'admin', DISABLED, 'none') or not isinstance(intent.get('cidrs'), list):
        fail('the RDP intent must come from allow-list.py rdp-intent')
    if (intent['mode'] in (DISABLED, 'none')) != (not intent['cidrs']):
        fail(f'the RDP intent "{intent["mode"]}" does not match its list')
    return intent


def read_policy():
    """The policy kubectl printed on stdin, {} when it printed nothing (--ignore-not-found)."""
    text = sys.stdin.read().strip()
    return json.loads(text) if text else {}


def _covers(blocks, address):
    return any(address in ipaddress.ip_network(b, strict=False) for b in blocks)


def _rule_matches(rule, address):
    """Whether one rule of the DENY policy applies to a connection from address to port 3389 (Istio's semantics: an
    empty or missing field matches anything; every field of a source must match; any source or operation may)."""
    operations = [t.get('operation') or {} for t in rule.get('to') or []]
    if operations and not any(not op.get('ports') or RDP_PORT in op['ports'] for op in operations):
        return False
    sources = [f.get('source') or {} for f in rule.get('from') or []]
    if not sources:
        return True
    for source in sources:
        unknown = set(k for k, v in source.items() if v) - {'notRemoteIpBlocks', 'remoteIpBlocks'}
        if unknown:
            fail(f'the RDP policy has source fields this check does not know ({", ".join(sorted(unknown))})')
        if source.get('notRemoteIpBlocks') and _covers(source['notRemoteIpBlocks'], address):
            continue
        if source.get('remoteIpBlocks') and not _covers(source['remoteIpBlocks'], address):
            continue
        return True
    return False


def admits(policy, address):
    """Whether the gateway lets a connection from address through to the desktop's port 3389. No policy: nothing on
    the gateway turns it away (whether a listener exists is for the caller to check)."""
    address = ipaddress.ip_address(address)
    spec = policy.get('spec') or {}
    if not spec:
        return True
    if spec.get('action', 'ALLOW') != 'DENY':
        fail('ubuntu-desktop-rdp-allowlist is not a DENY policy; the chart writes one (authorizationpolicy.yaml)')
    return not any(_rule_matches(rule, address) for rule in spec.get('rules') or [])


def admitted(policy):
    """The networks the policy lets through: the notRemoteIpBlocks of its rules on port 3389 that still admit them."""
    blocks = []
    for rule in (policy.get('spec') or {}).get('rules') or []:
        for entry in rule.get('from') or []:
            blocks += (entry.get('source') or {}).get('notRemoteIpBlocks') or []
    blocks = list(dict.fromkeys(str(ipaddress.ip_network(b, strict=False)) for b in blocks))
    return [b for b in blocks if policy and admits(policy, ipaddress.ip_network(b).network_address)]


def rdp_policy(policy, intent):
    """The policy to write back: the chart's own rule with the intent's list, or, disabled, one rule that closes port
    3389 to every address. Everything else (selector, action, metadata with its resourceVersion) stays."""
    if not policy:
        fail('ubuntu-desktop-rdp-allowlist is not on the cluster; there is nothing to rewrite')
    if intent['mode'] == 'none':
        fail('no RDP list is configured, so the policy is not rewritten; "rdp": "disabled" turns direct RDP off')
    spec = policy.get('spec') or {}
    if spec.get('action') != 'DENY':
        fail('ubuntu-desktop-rdp-allowlist is not a DENY policy; the chart writes one (authorizationpolicy.yaml)')
    rule = {'to': [{'operation': {'ports': [RDP_PORT]}}]}
    if intent['mode'] != DISABLED:
        rule['from'] = [{'source': {'notRemoteIpBlocks': intent['cidrs']}}]
    return {**policy, 'spec': {**spec, 'rules': [rule]}}


def rdp_verify(policy, intent, before):
    """None when the policy on the cluster does what the intent says, else why not (counts only, no addresses)."""
    if not policy:
        return 'not on the cluster after the update'
    wanted = [ipaddress.ip_network(c) for c in intent['cidrs']]
    shut_out = [ipaddress.ip_network(b).network_address for b in before
                if not any(ipaddress.ip_network(b).subnet_of(w) for w in wanted
                           if ipaddress.ip_network(b).version == w.version)]
    if intent['mode'] == DISABLED:
        if not any(not rule.get('from') and _rule_matches(rule, STRANGER) for rule in policy['spec'].get('rules') or []):
            return 'no rule closes port 3389 to every address, so direct RDP is not off'
    else:
        if sorted(admitted(policy)) != sorted(intent['cidrs']):
            return f'lets {len(admitted(policy))} networks through, not the {len(intent["cidrs"])} of the list'
        refused = sum(not admits(policy, w.network_address) for w in wanted)
        if refused:
            return f'{refused} of the {len(wanted)} listed networks are still turned away'
    still = sum(admits(policy, a) for a in shut_out)
    if still:
        return f'{still} of the {len(shut_out)} revoked networks still get through'
    if admits(policy, STRANGER):
        return 'an address on no list gets through'
    return None


def main(argv):
    if len(argv) >= 2 and argv[0] == 'admin':
        csv = argv[1] == '--csv'
        networks = parse('ADMIN_CIDRS', argv[2] if csv and len(argv) > 2 else (None if csv else argv[1]))
        print(','.join(networks) if csv else json.dumps(networks))
    elif len(argv) == 3 and argv[0] == 'file' and argv[1] in ('admin', 'rdp'):
        networks = from_file(argv[1])
        if networks == DISABLED:
            print(f'rdp list: contabo-k3s/{FILE.name} says "disabled" (direct RDP off)', file=sys.stderr)
            print(DISABLED)
            return
        secret = 'ADMIN_CIDRS' if argv[1] == 'admin' else 'UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS'
        where = f'contabo-k3s/{FILE.name} ({len(networks)} entries)' if networks else f'secret {secret}'
        print(f'{argv[1]} list: from {where}', file=sys.stderr)
        print(json.dumps(networks) if networks else argv[2])
    elif len(argv) == 3 and argv[0] == 'rdp':
        print(json.dumps(rdp_intent(argv[1], argv[2])['cidrs']))
    elif len(argv) == 3 and argv[0] == 'rdp-intent':
        print(json.dumps(rdp_intent(argv[1], argv[2])))
    elif len(argv) == 2 and argv[0] == 'rdp-policy':
        print(json.dumps(rdp_policy(read_policy(), load_intent(argv[1]))))
    elif len(argv) == 1 and argv[0] == 'rdp-admitted':
        print(json.dumps(admitted(read_policy())))
    elif len(argv) == 3 and argv[0] == 'rdp-verify':
        problem = rdp_verify(read_policy(), load_intent(argv[1]), json.loads(argv[2] or '[]'))
        if problem:
            fail(f'ubuntu-desktop-rdp-allowlist: {problem}')
        print('ubuntu-desktop-rdp-allowlist: verified on the cluster', file=sys.stderr)
    else:
        fail('usage: allow-list.py admin [--csv] <list> | rdp|rdp-intent <rdp> <admin JSON list> | file admin|rdp <secret>'
             ' | rdp-policy <intent> | rdp-admitted | rdp-verify <intent> <before JSON list>  (policies on stdin)')


if __name__ == '__main__':
    main(sys.argv[1:])
