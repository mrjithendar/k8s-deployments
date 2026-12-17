#!/usr/bin/env python3
"""Read-only look at the node for the linux_desktop role: prints one JSON object and changes nothing. Run by
tasks/facts.yml (ansible.builtin.script) before and after every change, so the two can be compared.
Argument: the desktop user's name (its slice limits and sessions are read)."""
import glob
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time

USER = sys.argv[1] if len(sys.argv) > 1 else 'jithendar'


def run(*cmd, timeout=30):
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return done.returncode, done.stdout, done.stderr
    except (OSError, subprocess.TimeoutExpired) as error:
        return 127, '', str(error)


def out(*cmd):
    return run(*cmd)[1].strip()


def sha256(path):
    try:
        with open(path, 'rb') as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return None


def meminfo():
    values = {}
    with open('/proc/meminfo') as f:
        for line in f:
            key, rest = line.split(':', 1)
            values[key] = int(rest.split()[0]) * 1024
    return values


def filesystem(path):
    st = os.statvfs(path)
    return {'path': path, 'size': st.f_blocks * st.f_frsize, 'available': st.f_bavail * st.f_frsize,
            'inodes': st.f_files, 'inodes_free': st.f_favail}


def unit_state(unit):
    code, text, _ = run('systemctl', 'show', unit, '-p', 'LoadState,ActiveState,SubState,UnitFileState')
    return dict(line.split('=', 1) for line in text.splitlines() if '=' in line) if code == 0 else {}


def netplan():
    files, renderers = {}, set()
    for path in sorted(glob.glob('/etc/netplan/*.yaml') + glob.glob('/lib/netplan/*.yaml')
                       + glob.glob('/run/netplan/*.yaml')):
        files[path] = sha256(path)
        try:
            text = open(path).read()
        except OSError:
            continue
        renderers.update(re.findall(r'^\s*renderer:\s*([A-Za-z]+)', text, re.M))
    return {'files': files, 'renderers': sorted(renderers)}


def interfaces():
    code, text, _ = run('ip', '-j', 'addr', 'show')
    result = {}
    if code != 0:
        return result
    for link in json.loads(text or '[]'):
        name = link.get('ifname')
        # Pod veth pairs come and go with the pods: not the node's own network.
        if name.startswith(('veth', 'cali', 'lxc')):
            continue
        result[name] = {'state': link.get('operstate'), 'mtu': link.get('mtu'),
                        'addresses': sorted(f"{a['local']}/{a['prefixlen']}" for a in link.get('addr_info', []))}
    return result


def routes():
    code, text, _ = run('ip', '-j', 'route', 'show', 'table', 'main')
    if code != 0:
        return []
    return sorted(f"{r.get('dst')} via {r.get('gateway', '-')} dev {r.get('dev')}" for r in json.loads(text or '[]')
                  if not str(r.get('dev', '')).startswith(('veth', 'cali')))


def kubelet_reservations():
    """--kubelet-arg values about reservations and eviction, from the k3s config files and the agent's command line.
    Only those arguments: the files also hold the join token."""
    found = {}
    pattern = re.compile(r'(system-reserved|kube-reserved|eviction-[a-z-]+|enforce-node-allocatable|'
                         r'reserved-cpus)=[^\s"\',\]]+(?:,[a-z.]+=[^\s"\',\]]+)*')
    paths = ['/etc/rancher/k3s/config.yaml'] + sorted(glob.glob('/etc/rancher/k3s/config.yaml.d/*.yaml'))
    for path in paths:
        try:
            text = open(path).read()
        except OSError:
            continue
        hits = [m.group(0) for m in pattern.finditer(text)]
        if hits:
            found[path] = hits
    code, text, _ = run('systemctl', 'show', 'k3s-agent', '-p', 'ExecStart')
    hits = [m.group(0) for m in pattern.finditer(text)] if code == 0 else []
    if hits:
        found['k3s-agent.service'] = hits
    return found


def kubepods_memory():
    for path in ('/sys/fs/cgroup/kubepods.slice/memory.current', '/sys/fs/cgroup/kubepods/memory.current',
                 '/sys/fs/cgroup/memory/kubepods.slice/memory.usage_in_bytes',
                 '/sys/fs/cgroup/memory/kubepods/memory.usage_in_bytes'):
        try:
            return int(open(path).read().strip())
        except (OSError, ValueError):
            continue
    return None


def user_slice():
    code, text, _ = run('id', '-u', USER)
    if code != 0:
        return {'exists': False}
    uid = text.strip()
    props = ('MemoryHigh,MemoryMax,MemorySwapMax,CPUQuotaPerSecUSec,CPUWeight,IOWeight,TasksMax,MemoryCurrent,'
             'ActiveState')
    code, text, _ = run('systemctl', 'show', f'user-{uid}.slice', '-p', props)
    slice_props = dict(line.split('=', 1) for line in text.splitlines() if '=' in line) if code == 0 else {}
    groups = out('id', '-nG', USER).split()
    sessions = []
    code, text, _ = run('loginctl', 'list-sessions', '--no-legend')
    for line in text.splitlines():
        fields = line.split()
        if len(fields) >= 3 and fields[2] == USER:
            sessions.append(fields[0])
    shell = out('pgrep', '-u', USER, '-x', 'gnome-shell').split()
    return {'exists': True, 'uid': int(uid), 'groups': groups, 'slice': slice_props, 'sessions': sessions,
            'gnome_shell': bool(shell),
            'xorg': run('pgrep', '-u', USER, '-f', 'Xorg.*xrdp')[0] == 0,
            'load': slice_load(uid), 'rendering': rendering(shell[0] if shell else None)}


def read_text(path):
    try:
        with open(path, encoding='utf-8') as handle:
            return handle.read()
    except OSError:
        return ''


def keyed(text):
    """'key value' lines (cpu.stat, memory.events) as a dict of ints."""
    pairs = (line.split() for line in text.splitlines())
    return {fields[0]: int(fields[1]) for fields in pairs if len(fields) == 2 and fields[1].isdigit()}


def pressure(text):
    """The 'some' line of a PSI file: the share of time some task waited, over 10 s and 60 s."""
    for line in text.splitlines():
        if line.startswith('some '):
            fields = dict(item.split('=', 1) for item in line.split()[1:] if '=' in item)
            return {'avg10': float(fields.get('avg10', 0)), 'avg60': float(fields.get('avg60', 0))}
    return None


def slice_load(uid):
    """Is the desktop held back by its own limits? CPU throttling, memory reclaim above MemoryHigh, and stalls."""
    base = f'/sys/fs/cgroup/user.slice/user-{uid}.slice'
    if not os.path.isdir(base):
        return None
    cpu = keyed(read_text(f'{base}/cpu.stat'))
    events = keyed(read_text(f'{base}/memory.events'))
    return {'cpu_periods': cpu.get('nr_periods', 0), 'cpu_throttled': cpu.get('nr_throttled', 0),
            'cpu_throttled_usec': cpu.get('throttled_usec', 0), 'memory_high_events': events.get('high', 0),
            'memory_max_events': events.get('max', 0), 'oom_kills': events.get('oom_kill', 0),
            'cpu_pressure': pressure(read_text(f'{base}/cpu.pressure')),
            'memory_pressure': pressure(read_text(f'{base}/memory.pressure'))}


def rendering(shell_pid):
    """How GNOME draws: with no GPU (/dev/dri) it draws with the CPU, through Mesa's llvmpipe (libLLVM mapped)."""
    maps = read_text(f'/proc/{shell_pid}/maps') if shell_pid else ''
    drivers = {os.path.basename(line.split()[-1]) for line in maps.splitlines()
               if '/dri/' in line and line.split()[-1].endswith('.so')}
    return {'gpu': bool(glob.glob('/dev/dri/renderD*')), 'shell_running': bool(shell_pid),
            'llvm': 'libLLVM' in maps, 'gl_driver': sorted(drivers)}


def packages(names):
    code, text, _ = run('dpkg-query', '-W', '-f', '${Package}\t${db:Status-Abbrev}\n', *names)
    return sorted(line.split('\t')[0] for line in text.splitlines() if '\t' in line and line.split('\t')[1].startswith('ii'))


def xrdp_build():
    """The xrdp that systemd starts: the role's build in /usr/local (linux_desktop_xrdp_source) or Ubuntu's package."""
    for path in ('/usr/local/sbin/xrdp', '/usr/sbin/xrdp'):
        if os.path.exists(path):
            code, text, err = run(path, '--version')
            match = re.search(r'xrdp\s+v?([0-9][0-9.]*)', text + err)
            return {'path': path, 'version': match.group(1) if match else ''}
    return {}


def xrdp_sessions():
    """Running xrdp desktops, of any user: an Xorg started by xrdp-sesman with xrdp's xorg.conf."""
    code, text, _ = run('pgrep', '-f', r'Xorg :[0-9]+ .*xrdp/xorg\.conf')
    return len(text.split()) if code == 0 else 0


def apt_lists_age():
    stamps = [os.path.getmtime(p) for p in glob.glob('/var/lib/apt/lists/*_InRelease')]
    return int(time.time() - max(stamps)) if stamps else None


def main():
    mem = meminfo()
    root = filesystem('/')
    os_release = dict(re.findall(r'^([A-Z_]+)="?([^"\n]*)"?$', open('/etc/os-release').read(), re.M))
    display_managers = {u: unit_state(u) for u in ('gdm.service', 'gdm3.service', 'lightdm.service', 'sddm.service',
                                                    'display-manager.service')}
    services = {u: unit_state(u) for u in ('k3s-agent.service', 'k3s.service', 'ssh.service', 'xrdp.service',
                                           'xrdp-sesman.service', 'NetworkManager.service', 'systemd-networkd.service',
                                           'systemd-resolved.service', 'gnome-remote-desktop.service',
                                           'ufw.service', 'spice-vdagentd.service', 'spice-vdagentd.socket')}
    desktops = packages(['ubuntu-desktop', 'ubuntu-desktop-minimal', 'gnome-shell', 'xfce4', 'kde-plasma-desktop',
                         'mate-desktop-environment', 'lxde', 'cinnamon', 'xrdp', 'xorgxrdp', 'tigervnc-standalone-server',
                         'x11vnc', 'gnome-remote-desktop', 'network-manager', 'gdm3', 'firefox'])
    pids_max = None
    try:
        pids_max = int(open('/proc/sys/kernel/pid_max').read())
    except (OSError, ValueError):
        pass
    resolv = os.path.realpath('/etc/resolv.conf')
    dns_ok = True
    try:
        socket.getaddrinfo('github.com', 443)
    except OSError:
        dns_ok = False
    ufw_added = [line[4:] for line in out('ufw', 'show', 'added').splitlines() if line.startswith('ufw ')]
    print(json.dumps({
        'hostname': socket.gethostname(),
        'os': {'id': os_release.get('ID'), 'version_id': os_release.get('VERSION_ID'),
               'codename': os_release.get('VERSION_CODENAME')},
        'architecture': os.uname().machine,
        'cpus': os.cpu_count(),
        'memory': {'total': mem.get('MemTotal'), 'available': mem.get('MemAvailable'),
                   'swap_total': mem.get('SwapTotal'), 'swap_free': mem.get('SwapFree')},
        'root_fs': root,
        'load': os.getloadavg(),
        'processes': len([p for p in os.listdir('/proc') if p.isdigit()]),
        'pid_max': pids_max,
        'default_target': out('systemctl', 'get-default'),
        'display_managers': display_managers,
        'services': services,
        'installed': desktops,
        'listeners': out('ss', '-Hlntu'),
        'ufw': {'status': out('ufw', 'status').splitlines()[:1], 'added': ufw_added,
                'default': out('sh', '-c', "ufw status verbose | sed -n 's/^Default: //p'")},
        'netplan': netplan(),
        'networkmanager_conf': sorted(glob.glob('/etc/NetworkManager/conf.d/*.conf')),
        'interfaces': interfaces(),
        'routes': routes(),
        'resolv_conf': {'target': resolv, 'sha256': sha256(resolv)},
        'dns_ok': dns_ok,
        'kubelet_reservations': kubelet_reservations(),
        'kubepods_memory': kubepods_memory(),
        'user': user_slice(),
        'xrdp': xrdp_build(),
        'xrdp_sessions': xrdp_sessions(),
        'apt_lists_age_seconds': apt_lists_age(),
        'cgroup_v2': os.path.exists('/sys/fs/cgroup/cgroup.controllers'),
        'sleep_targets': {t: unit_state(t).get('LoadState') for t in ('sleep.target', 'suspend.target',
                                                                      'hibernate.target', 'hybrid-sleep.target')},
        'ss_available': shutil.which('ss') is not None,
    }))


if __name__ == '__main__':
    main()
