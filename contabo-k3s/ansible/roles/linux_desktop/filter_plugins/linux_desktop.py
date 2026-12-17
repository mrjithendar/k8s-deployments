"""Filters of the linux_desktop role: what the playbook reads from the node and from the Kubernetes API, turned into
plain facts on the machine running Ansible. Nothing here reaches a server. Tested by tests/test_contabo_desktop.py."""
import ipaddress
import re

# Kubernetes quantities: binary and decimal suffixes, and CPU millicores.
_BINARY = {'Ki': 2**10, 'Mi': 2**20, 'Gi': 2**30, 'Ti': 2**40, 'Pi': 2**50, 'Ei': 2**60}
_DECIMAL = {'n': 1e-9, 'u': 1e-6, 'm': 1e-3, '': 1, 'k': 1e3, 'K': 1e3, 'M': 1e6, 'G': 1e9, 'T': 1e12, 'P': 1e15,
            'E': 1e18}


def quantity(value):
    """A Kubernetes quantity ("512Mi", "1.5", "250m", "2G") as a number: bytes for memory, cores for CPU."""
    if value is None or value == '':
        return 0.0
    if isinstance(value, (int, float)):
        return float(value)
    match = re.fullmatch(r'([+-]?[0-9.]+(?:[eE][+-]?[0-9]+)?)([A-Za-z]*)', str(value).strip())
    if not match:
        raise ValueError(f'not a Kubernetes quantity: {value!r}')
    number, suffix = float(match.group(1)), match.group(2)
    if suffix in _BINARY:
        return number * _BINARY[suffix]
    if suffix in _DECIMAL:
        return number * _DECIMAL[suffix]
    raise ValueError(f'not a Kubernetes quantity: {value!r}')


def _pod_requests(pod):
    """CPU (cores) and memory (bytes) a pod asks for, as the scheduler counts them: the larger of the sum of its
    containers and its largest init container, plus its overhead."""
    spec = pod.get('spec', {})

    def total(containers, key):
        return sum(quantity(c.get('resources', {}).get('requests', {}).get(key)) for c in containers or [])

    def largest(containers, key):
        return max([quantity(c.get('resources', {}).get('requests', {}).get(key)) for c in containers or []] or [0])

    result = {}
    for key in ('cpu', 'memory'):
        # Native sidecars (init containers with restartPolicy Always) run for the pod's whole life.
        sidecars = [c for c in spec.get('initContainers') or [] if c.get('restartPolicy') == 'Always']
        plain_init = [c for c in spec.get('initContainers') or [] if c.get('restartPolicy') != 'Always']
        running = total(spec.get('containers'), key) + total(sidecars, key)
        result[key] = max(running, largest(plain_init, key)) + quantity((spec.get('overhead') or {}).get(key))
    return result


def node_summary(node, pods, pvs, pvcs=None):
    """What the preflight needs to know about one node: Ready, pressure conditions, capacity and allocatable, the
    requests of the pods bound to it, which of them keep state, and the local volumes pinned to it.
    node: `kubectl get node <name> -o json`; pods: `kubectl get pods -A --field-selector spec.nodeName=<name> -o json`;
    pvs: `kubectl get pv -o json`; pvcs: `kubectl get pvc -A -o json` (optional, names the claim of each volume)."""
    name = node['metadata']['name']
    labels = node['metadata'].get('labels', {})
    conditions = {c['type']: c['status'] for c in node.get('status', {}).get('conditions', [])}
    capacity = node.get('status', {}).get('capacity', {})
    allocatable = node.get('status', {}).get('allocatable', {})
    active = [p for p in pods.get('items', []) if p.get('status', {}).get('phase') not in ('Succeeded', 'Failed')]
    requests = {'cpu': 0.0, 'memory': 0.0}
    stateful = []
    for pod in active:
        r = _pod_requests(pod)
        requests['cpu'] += r['cpu']
        requests['memory'] += r['memory']
        owners = [o.get('kind') for o in pod['metadata'].get('ownerReferences', [])]
        claims = [v['persistentVolumeClaim']['claimName'] for v in pod.get('spec', {}).get('volumes', [])
                  if v.get('persistentVolumeClaim')]
        if claims or any(k in ('StatefulSet', 'Cluster') for k in owners):
            stateful.append({'namespace': pod['metadata'].get('namespace'), 'name': pod['metadata']['name'],
                             'owners': owners, 'claims': claims})
    unhealthy = []
    for pod in active:
        statuses = pod.get('status', {}).get('containerStatuses', []) or []
        ready = pod.get('status', {}).get('phase') == 'Running' and all(s.get('ready') for s in statuses)
        if not ready:
            unhealthy.append(f"{pod['metadata'].get('namespace')}/{pod['metadata']['name']}")
    hostname = labels.get('kubernetes.io/hostname', name)
    local_volumes = []
    for pv in pvs.get('items', []):
        terms = (((pv.get('spec', {}).get('nodeAffinity') or {}).get('required') or {}).get('nodeSelectorTerms') or [])
        pinned = any(expr.get('key') == 'kubernetes.io/hostname' and expr.get('operator') == 'In'
                     and hostname in (expr.get('values') or [])
                     for term in terms for expr in term.get('matchExpressions') or [])
        if pinned:
            ref = pv.get('spec', {}).get('claimRef') or {}
            local_volumes.append({'name': pv['metadata']['name'],
                                  'claim': f"{ref.get('namespace')}/{ref.get('name')}" if ref else None,
                                  'capacity': pv.get('spec', {}).get('capacity', {}).get('storage'),
                                  'reclaim': pv.get('spec', {}).get('persistentVolumeReclaimPolicy')})
    return {
        'name': name,
        'ready': conditions.get('Ready') == 'True',
        'pressure': sorted(t for t, s in conditions.items() if t.endswith('Pressure') and s == 'True'),
        'unschedulable': bool(node.get('spec', {}).get('unschedulable')),
        'roles': sorted(k.split('/', 1)[1] for k in labels if k.startswith('node-role.kubernetes.io/')),
        'capacity': {'cpu': quantity(capacity.get('cpu')), 'memory': quantity(capacity.get('memory')),
                     'pods': int(quantity(capacity.get('pods')))},
        'allocatable': {'cpu': quantity(allocatable.get('cpu')), 'memory': quantity(allocatable.get('memory')),
                        'pods': int(quantity(allocatable.get('pods')))},
        'requests': requests,
        'pods': len(active),
        'unhealthy_pods': sorted(unhealthy),
        'stateful_pods': stateful,
        'local_volumes': local_volumes,
    }


# One line of `apt-get -s install`: "Inst name [old] (new ...)", "Remv name [old]", "Conf ...", "Purg ...".
_APT_LINE = re.compile(r'^(Inst|Remv|Purg) (\S+)(?: \[([^\]]+)\])?')


def apt_simulation(stdout, protected_patterns=(), forbidden_new=()):
    """`apt-get -s ...` output, sorted: new packages, upgrades of installed ones, removals; and which of them touch
    packages a production node depends on (protected_patterns, regular expressions matched against the whole name) or
    must never come with the desktop (forbidden_new, exact names)."""
    installs, upgrades, removals = [], [], []
    for line in (stdout or '').splitlines():
        match = _APT_LINE.match(line)
        if not match:
            continue
        verb, name, old = match.groups()
        name = name.split(':', 1)[0]
        if verb == 'Inst':
            (upgrades if old else installs).append(name)
        else:
            removals.append(name)

    def protected(names):
        return sorted({n for n in names for p in protected_patterns if re.fullmatch(p, n)})

    return {
        'installs': sorted(set(installs)),
        'upgrades': sorted(set(upgrades)),
        'removals': sorted(set(removals)),
        'protected_upgrades': protected(upgrades),
        'protected_removals': protected(removals),
        'protected_installs': protected(installs),
        'forbidden_installs': sorted(set(installs) & set(forbidden_new)),
    }


def listeners(ss_output):
    """`ss -Hlntu` output as [{'proto', 'address', 'port'}], one per listening socket, address without brackets or
    interface suffix ("0.0.0.0", "::", "127.0.0.1", "10.0.0.5")."""
    found = []
    for line in (ss_output or '').splitlines():
        fields = line.split()
        if len(fields) < 5:
            continue
        proto, local = fields[0], fields[4]
        address, _, port = local.rpartition(':')
        address = address.strip('[]').split('%', 1)[0]
        if address == '*':
            address = '0.0.0.0'
        found.append({'proto': proto, 'address': address, 'port': port})
    unique = {(f['proto'], f['address'], f['port']): f for f in found}
    return [unique[k] for k in sorted(unique)]


def is_loopback(address):
    try:
        return ipaddress.ip_address(address).is_loopback
    except ValueError:
        return False


def exposed(found):
    """The listening sockets other machines could reach: every address but loopback."""
    return [f for f in found if not is_loopback(f['address'])]


def new_exposed(before, after):
    """Sockets on a non-loopback address now that were not there before, by protocol and port: what this role could
    have opened to the network. A port that moved between addresses is not new."""
    seen = {(f['proto'], f['port']) for f in exposed(before)}
    return [f for f in exposed(after) if (f['proto'], f['port']) not in seen]


def private_address(address):
    """True for an address no one on the internet can reach directly: RFC 1918, CGNAT (100.64.0.0/10, where Tailscale
    puts its nodes) and IPv6 unique local. Loopback is handled apart."""
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return False
    if ip.version == 4:
        return ip.is_private and not ip.is_loopback and not ip.is_unspecified or ip in ipaddress.ip_network(
            '100.64.0.0/10')
    return ip in ipaddress.ip_network('fc00::/7')


def address_kind(address):
    """'loopback', 'private', 'all addresses' (0.0.0.0, ::, *) or 'public', for reports that must not show the address."""
    if address in ('*', '0.0.0.0', '::', '[::]'):
        return 'all addresses'
    try:
        ip = ipaddress.ip_address(address.strip('[]'))
    except ValueError:
        return 'unknown'
    if ip.is_loopback:
        return 'loopback'
    return 'private' if private_address(str(ip)) else 'public'


def reservation_plan(summary, reserve_cpu, reserve_memory, kubepods_memory_bytes=0, margin=0.9, previous_cpu=0,
                     previous_memory=0):
    """What reserving reserve_cpu and reserve_memory (Kubernetes quantities) for the desktop and the system would leave
    the node's pods. Allocatable drops by the reservation on top of what the kubelet already keeps back (capacity minus
    allocatable today: eviction threshold and any earlier reservation), so nothing is counted twice. It must still
    hold every request bound to the node, and the memory the pods use now must stay under margin of it: the kubelet
    caps the pods' cgroup at allocatable plus the eviction threshold, so less than they use would OOM-kill them.
    previous_cpu and previous_memory: this role's reservation already in force (it is in allocatable today), which the
    new one replaces."""
    cpu = quantity(reserve_cpu) - quantity(previous_cpu)
    memory = quantity(reserve_memory) - quantity(previous_memory)
    capacity, allocatable, requests = summary['capacity'], summary['allocatable'], summary['requests']
    new = {'cpu': allocatable['cpu'] - cpu, 'memory': allocatable['memory'] - memory}
    problems = []
    if new['cpu'] < requests['cpu']:
        problems.append(f"CPU: {new['cpu']:.2f} cores would be allocatable, the pods on the node request "
                        f"{requests['cpu']:.2f}")
    if new['memory'] < requests['memory']:
        problems.append(f"memory: {new['memory'] / 2**30:.2f} GiB would be allocatable, the pods on the node request "
                        f"{requests['memory'] / 2**30:.2f} GiB")
    if kubepods_memory_bytes and kubepods_memory_bytes > new['memory'] * margin:
        problems.append(f"memory: the pods use {kubepods_memory_bytes / 2**30:.2f} GiB now, more than "
                        f"{margin:.0%} of the {new['memory'] / 2**30:.2f} GiB they would be capped at")
    return {
        'capacity': capacity,
        'allocatable_now': allocatable,
        'allocatable_after': new,
        'already_kept_back': {'cpu': capacity['cpu'] - allocatable['cpu'] - quantity(previous_cpu),
                              'memory': capacity['memory'] - allocatable['memory'] - quantity(previous_memory)},
        'problems': problems,
        'ok': not problems,
    }


def gib(value, digits=1):
    return round(float(value) / 2**30, digits)


# systemd time spans as `systemctl show` prints them: "5s", "1.500000s", "1s 500ms", "500ms", "infinity".
_SPAN = {'us': 1, 'ms': 1000, 's': 1_000_000, 'min': 60_000_000}


def timespan_usec(text):
    """A systemd time span in microseconds; None for "infinity", "" or anything unreadable."""
    text = str(text or '').strip()
    if not text or text == 'infinity':
        return None
    total = 0.0
    for part in text.split():
        match = re.fullmatch(r'([0-9.]+)(us|ms|s|min)', part)
        if not match:
            return None
        total += float(match.group(1)) * _SPAN[match.group(2)]
    return round(total)


def slice_mismatches(props, wanted):
    """Names of the slice limits that differ from what the role set: `props` is `systemctl show` of the slice (strings),
    `wanted` the role's values (memory in bytes, CPUQuota as "500%", weights and TasksMax as numbers). A limit the
    probe did not read counts as a mismatch: the check is that every limit is in force, not only some."""
    wrong = []
    for name, value in wanted.items():
        have = str(props.get('CPUQuotaPerSecUSec' if name == 'CPUQuota' else name, '')).strip()
        if name == 'CPUQuota':
            percent = str(value).strip().rstrip('%')
            ok = percent.replace('.', '', 1).isdigit() and timespan_usec(have) == round(float(percent) * 10_000)
        else:
            ok = have == str(int(value))
        if not ok:
            wrong.append(name)
    return wrong


def without_module(modules, name):
    """cloud-init's module list (cloud.cfg) without one module. An entry is a name ("set_passwords"), a list
    (["set_passwords", "always"]) or a mapping ({"name": ..., "frequency": ...}); a dash or an underscore in the name
    means the same module to cloud-init."""
    def module_name(entry):
        if isinstance(entry, str):
            raw = entry
        elif isinstance(entry, (list, tuple)) and entry:
            raw = entry[0]
        elif isinstance(entry, dict):
            raw = entry.get('name', '')
        else:
            raw = ''
        return str(raw).strip().replace('-', '_')
    wanted = str(name).replace('-', '_')
    return [entry for entry in (modules or []) if module_name(entry) != wanted]


class FilterModule:
    def filters(self):
        return {
            'ld_quantity': quantity,
            'ld_node_summary': node_summary,
            'ld_apt_simulation': apt_simulation,
            'ld_listeners': listeners,
            'ld_exposed': exposed,
            'ld_new_exposed': new_exposed,
            'ld_private_address': private_address,
            'ld_address_kind': address_kind,
            'ld_reservation_plan': reservation_plan,
            'ld_gib': gib,
            'ld_timespan_usec': timespan_usec,
            'ld_slice_mismatches': slice_mismatches,
            'ld_without_module': without_module,
        }
