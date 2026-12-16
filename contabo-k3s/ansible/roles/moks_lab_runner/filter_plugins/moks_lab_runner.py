"""Filters of role moks_lab_runner: what `systemctl show` and the runner print, turned into plain facts on the machine
running Ansible. Nothing here reaches a server. Tested by tests/test_linux_lab_runner.py."""
import json
import re

try:
    from ansible.errors import AnsibleFilterError
except ImportError:  # the unit tests run without Ansible
    AnsibleFilterError = ValueError

# systemd time spans as `systemctl show` prints them: "2s", "1.500000s", "1s 500ms", "500ms", "infinity".
_SPAN = {'us': 1, 'ms': 1000, 's': 1_000_000, 'min': 60_000_000}
_SIZE = {'': 1, 'K': 2**10, 'M': 2**20, 'G': 2**30, 'T': 2**40}
# The credentials the runner handles: enrolment keys (jk_...) and its own (lr_...). Never printed.
_SECRET = re.compile(r'\b(jk|lr)_[A-Za-z0-9_\-]{4,}')


def mlr_props(text):
    """`systemctl show` output ("Key=value" lines) as a dict of strings."""
    props = {}
    for line in str(text or '').splitlines():
        key, sep, value = line.partition('=')
        if sep and key.strip():
            props[key.strip()] = value.strip()
    return props


def mlr_usec(text):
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


def mlr_bytes(value):
    """A size as systemd reads it in a unit file ("1G", "1536M", "512K", "1073741824"): binary multiples."""
    match = re.fullmatch(r'\s*([0-9]+)\s*([KMGT]?)\s*', str(value or ''))
    if not match:
        raise AnsibleFilterError('not a size systemd reads: %r' % (value,))
    return int(match.group(1)) * _SIZE[match.group(2)]


def mlr_slice_mismatches(props, wanted):
    """Names of the slice limits that differ from the role's: `props` is `systemctl show` of the slice, `wanted` the
    role's values (MemoryHigh and MemoryMax as sizes, CPUQuota as "200%", TasksMax as a number). A limit the probe did
    not read counts as a mismatch."""
    wrong = []
    for name, value in wanted.items():
        have = str(props.get('CPUQuotaPerSecUSec' if name == 'CPUQuota' else name, '')).strip()
        try:
            if name == 'CPUQuota':
                ok = mlr_usec(have) == round(float(str(value).strip().rstrip('%')) * 10_000)
            elif name in ('MemoryHigh', 'MemoryMax'):
                ok = have == str(mlr_bytes(value))
            else:
                ok = have == str(int(value))
        except (ValueError, AnsibleFilterError):
            ok = False
        if not ok:
            wrong.append(name)
    return wrong


def mlr_json(text):
    """The runner's JSON answer (the last line that is a JSON object), or {} when it printed none."""
    for line in reversed(str(text or '').strip().splitlines()):
        line = line.strip()
        if line.startswith('{'):
            try:
                value = json.loads(line)
            except ValueError:
                continue
            return value if isinstance(value, dict) else {}
    try:
        value = json.loads(str(text or ''))
    except ValueError:
        return {}
    return value if isinstance(value, dict) else {}


def mlr_redact(text):
    """Text that may be printed: any enrolment key or runner credential in it replaced by <hidden>."""
    return _SECRET.sub('<hidden>', str(text or ''))


def mlr_os_release(text):
    """/etc/os-release as a dict ("ID", "VERSION_ID", "PRETTY_NAME", ...), quotes removed."""
    out = {}
    for line in str(text or '').splitlines():
        key, sep, value = line.strip().partition('=')
        if sep and re.fullmatch(r'[A-Z_]+', key):
            out[key] = value.strip().strip('"').strip("'")
    return out


def mlr_meminfo(text):
    """/proc/meminfo as a dict of bytes ("MemTotal", "MemAvailable", ...)."""
    out = {}
    for line in str(text or '').splitlines():
        match = re.fullmatch(r'\s*(\w+(?:\(\w+\))?):\s+([0-9]+)(?:\s+kB)?\s*', line)
        if match:
            out[match.group(1)] = int(match.group(2)) * (1024 if line.rstrip().endswith('kB') else 1)
    return out


def mlr_df_avail(text):
    """Bytes available from `df -B1 --output=avail <path>` (0 when it printed no number)."""
    numbers = re.findall(r'^\s*([0-9]+)\s*$', str(text or ''), re.M)
    return int(numbers[-1]) if numbers else 0


def mlr_keep(releases, keep, protected=()):
    """Which release directories to delete: `releases` is find's files list (path, mtime); the `keep` newest stay, and
    so does every path in `protected` (what current and previous point to)."""
    ordered = sorted(releases, key=lambda f: (f.get('mtime', 0), f.get('path', '')), reverse=True)
    protected = {str(p).rstrip('/') for p in protected if p}
    return [f['path'] for f in ordered[int(keep):] if f['path'].rstrip('/') not in protected]


# Actions after which the runner must be registered, and the meaning of verify's exit codes (contract, section 3).
NEEDS_REGISTRATION = ('register', 'verify', 'restart', 'upgrade', 'rollback')
VERIFY_EXIT = {0: 'ok', 1: 'failed', 3: 'not registered, run register'}
FAMILIES = ['AF_INET', 'AF_INET6', 'AF_UNIX']


def _row(name, ok, detail):
    return {'name': name, 'ok': bool(ok), 'detail': str(detail)}


def mlr_judge(f):
    """The checks after an action, as rows {name, ok, detail}. `f` holds what the role read (tasks/checks.yml):
    action, cfg (the role's paths and names), entry (getent passwd fields or None), id_lines (groups, password state),
    paths (stat by path), state, svc and slice (`systemctl show`), sudo (sudo -l -U output), status_rc, verify
    ({rc, out} or None), desktop_before and desktop_after."""
    action, cfg, paths, state = f['action'], f['cfg'], f['paths'], f['state']
    svc, slc = f.get('svc') or {}, f.get('slice') or {}
    entry, id_lines = f.get('entry'), list(f.get('id_lines') or [])
    user, group = cfg['user'], cfg['group']

    def path(name):
        return paths.get(name) or {'exists': False}

    def exists(name):
        return bool(path(name).get('exists'))

    rows = []
    owned = [cfg['base_dir'], cfg['config_dir'], cfg['state_dir'], cfg['service_unit'], cfg['slice_unit']]
    if action == 'uninstall':
        left = [p for p in owned if exists(p)]
        rows.append(_row('Runner removed (account, group, code, configuration, state, units)',
                         not state.get('account') and not state.get('group') and not left
                         and svc.get('LoadState', 'not-found') == 'not-found',
                         ('account %s left: its home is not the runner\'s' % user) if state.get('account')
                         else ('%d path(s) left' % len(left)) if left
                         else ('group %s left' % group) if state.get('group') else 'nothing left'))
    elif not state.get('anything'):
        rows.append(_row('Runner installed', action == 'status', 'not installed: run install'))
    else:
        groups = (id_lines[0] if id_lines else '').split()
        password = id_lines[-1].strip() if len(id_lines) > 1 else '?'
        rows.append(_row(
            'Account %s: system, nologin, password locked, its own group only' % user,
            entry is not None and int(entry[1]) < 1000 and entry[4] == cfg['state_dir']
            and entry[5] == '/usr/sbin/nologin' and groups == [group] and password == 'L',
            ('uid %s, home %s, shell %s, groups %s, password %s'
             % (entry[1], entry[4], entry[5], ' '.join(groups), password)) if entry is not None else 'no account'))
        sudo = str(f.get('sudo') or '')
        rows.append(_row('No sudo rights and no SSH key for %s' % user,
                         not exists('/etc/sudoers.d/' + user) and not exists(cfg['state_dir'] + '/.ssh')
                         and 'is not allowed to run sudo' in sudo,
                         (sudo.strip().splitlines() or ['sudo -l printed nothing'])[-1]))
        base, releases, current = path(cfg['base_dir']), path(cfg['releases_dir']), path(cfg['current'])
        rows.append(_row('Code owned by root, a current release in use',
                         state.get('installed') and all(d.get('exists') and d.get('pw_name') == 'root'
                                                        and not d.get('woth') for d in (base, releases))
                         and current.get('islnk'),
                         'release %s, version %s, previous %s' % (state.get('release') or 'none',
                                                                 state.get('version') or '?',
                                                                 state.get('previous') or 'none')))
        conf, conf_dir = path(cfg['config_file']), path(cfg['config_dir'])
        rows.append(_row('Configuration root:%s 0640, its directory 0750' % group,
                         conf.get('exists') and conf.get('pw_name') == 'root' and conf.get('gr_name') == group
                         and conf.get('mode') == '0640' and conf_dir.get('mode') == '0750'
                         and conf_dir.get('pw_name') == 'root' and conf_dir.get('gr_name') == group,
                         '%s %s' % (cfg['config_file'], conf.get('mode', 'missing'))))
        sdir, cred = path(cfg['state_dir']), path(cfg['credential'])
        rows.append(_row('State directory %s 0700, credential 0600' % user,
                         sdir.get('exists') and sdir.get('pw_name') == user and sdir.get('mode') == '0700'
                         and (not cred.get('exists') or (cred.get('mode') == '0600' and cred.get('pw_name') == user)),
                         '%s %s, %s' % (cfg['state_dir'], sdir.get('mode', 'missing'),
                                        ('credential ' + cred.get('mode', '?')) if cred.get('exists')
                                        else 'no credential')))
        wanted = {'User': user, 'Group': group, 'Slice': cfg['slice'], 'NoNewPrivileges': 'yes',
                  'ProtectSystem': 'strict', 'ProtectHome': 'yes', 'PrivateTmp': 'yes', 'PrivateDevices': 'yes',
                  'CapabilityBoundingSet': '', 'AmbientCapabilities': '', 'ReadWritePaths': cfg['state_dir']}
        wrong = [k for k, v in wanted.items() if k not in svc or svc[k] != v]
        if sorted(svc.get('RestrictAddressFamilies', '').split()) != FAMILIES:
            wrong.append('RestrictAddressFamilies')
        rows.append(_row('Service enabled, hardened, in %s' % cfg['slice'],
                         svc.get('LoadState') == 'loaded' and svc.get('UnitFileState') == 'enabled' and not wrong,
                         '%s, %s%s' % (svc.get('LoadState', '?'), svc.get('UnitFileState', '?'),
                                       (', not as the role sets: ' + ' '.join(wrong)) if wrong
                                       else ', User=%s ProtectHome=yes ProtectSystem=strict' % user)))
        limits = {'MemoryHigh': cfg['memory_high'], 'MemoryMax': cfg['memory_max'], 'CPUQuota': cfg['cpu_quota'],
                  'TasksMax': cfg['tasks_max']}
        slice_wrong = mlr_slice_mismatches(slc, limits)
        rows.append(_row('Slice limits in force (%s)' % cfg['slice'],
                         slc.get('LoadState') == 'loaded' and not slice_wrong,
                         ('not in force: ' + ', '.join(slice_wrong)) if slice_wrong
                         else ', '.join('%s %s' % kv for kv in limits.items())))
        registered = bool(state.get('registered'))
        if action in NEEDS_REGISTRATION:
            reg_ok = registered
        elif action == 'unregister':
            reg_ok = not registered
        else:
            reg_ok = True
        status_rc = f.get('status_rc')
        rows.append(_row('Registration', reg_ok,
                         ('registered as %s' % cfg['name'] if registered else 'not registered')
                         + (', paused' if state.get('paused') else '')
                         + ('' if status_rc in (None, '') else ', runner status exit %s' % status_rc)))
        active = svc.get('ActiveState', '?')
        if action == 'unregister':
            name, ok = 'Service stopped', active != 'active'
        elif registered:
            name, ok = 'Service running', active == 'active'
        else:
            name, ok = 'Service waiting for register', active != 'failed'
        rows.append(_row(name, ok, '%s (%s), restarts %s' % (active, svc.get('SubState', '?'),
                                                            svc.get('NRestarts', '?'))))
        verify = f.get('verify')
        if verify and verify.get('rc') not in (None, ''):
            rc = int(verify['rc'])
            out = re.sub(r'\s+', ' ', mlr_redact(verify.get('out') or '')).strip()[:200]
            rows.append(_row('Runner verify (probes, the site, one heartbeat)', rc == 0,
                             'exit %d: %s%s' % (rc, VERIFY_EXIT.get(rc, 'unexpected'),
                                                '' if rc == 0 or not out else ' (%s)' % out)))
    same = f.get('desktop_before') == f.get('desktop_after')
    rows.append(_row('Desktop account %s, its home and its slice unchanged' % cfg['desktop_user'], same,
                     ('as before' if (f.get('desktop_after') or {}).get('exists') else 'no such account') if same
                     else 'changed during this run'))
    for row in rows:
        row['detail'] = mlr_redact(row['detail'])
    return rows


class FilterModule:
    def filters(self):
        return {
            'mlr_props': mlr_props,
            'mlr_usec': mlr_usec,
            'mlr_bytes': mlr_bytes,
            'mlr_slice_mismatches': mlr_slice_mismatches,
            'mlr_json': mlr_json,
            'mlr_redact': mlr_redact,
            'mlr_keep': mlr_keep,
            'mlr_os_release': mlr_os_release,
            'mlr_meminfo': mlr_meminfo,
            'mlr_df_avail': mlr_df_avail,
            'mlr_judge': mlr_judge,
        }
