"""The MOKS Lab runner on linux-lab (Phase 17, KAN-190): role moks_lab_runner, playbook linux-lab-runner.yml and the
workflow "Linux Lab - Runner Management". The filters that judge what the host reports, the units and configuration
the role writes, and the guards: one host, read-only preflight and status, the enrolment key only where register
needs it, nothing of the personal desktop touched."""
import importlib.util
import json
from pathlib import Path
import re

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
ANSIBLE = ROOT / 'contabo-k3s/ansible'
ROLE = ANSIBLE / 'roles/moks_lab_runner'
TASKS = ROLE / 'tasks'
_spec = importlib.util.spec_from_file_location('moks_lab_runner_filters', ROLE / 'filter_plugins/moks_lab_runner.py')
F = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(F)

DEFAULTS = yaml.safe_load((ROLE / 'defaults/main.yml').read_text())
ACTIONS = ['preflight', 'install', 'configure', 'register', 'status', 'verify', 'restart', 'upgrade', 'rollback',
           'pause', 'resume', 'unregister', 'uninstall']

WORKFLOW_TEXT = (ROOT / '.github/workflows/linux-lab-runner.yml').read_text()
WORKFLOW = yaml.safe_load(WORKFLOW_TEXT)
JOB = WORKFLOW['jobs']['runner']
STEPS = JOB['steps']
DESKTOP_WORKFLOW_TEXT = (ROOT / '.github/workflows/linux-lab-desktop.yml').read_text()
DESKTOP_JOB = yaml.safe_load(DESKTOP_WORKFLOW_TEXT)['jobs']['desktop']

# Modules that change the machine they run on. Read-only files may use them only on the machine running Ansible.
MODIFYING = ('ansible.builtin.copy', 'ansible.builtin.template', 'ansible.builtin.file', 'ansible.builtin.user',
             'ansible.builtin.group', 'ansible.builtin.systemd_service', 'ansible.builtin.systemd',
             'ansible.builtin.service', 'ansible.builtin.lineinfile', 'ansible.builtin.blockinfile',
             'ansible.builtin.apt', 'ansible.builtin.package', 'ansible.builtin.unarchive', 'ansible.builtin.replace')


def tasks(name):
    return yaml.safe_load((TASKS / name).read_text())


def all_task_text():
    return '\n'.join(p.read_text() for p in sorted(TASKS.glob('*.yml')))


def step(name_part):
    return next(s for s in STEPS if name_part in str(s.get('name', '')))


def ansible_step():
    return next(s for s in STEPS if str(s.get('name', '')).startswith('${{ inputs.action }}'))


# --- Filters ---------------------------------------------------------------------------------------------------------

def test_props_reads_systemctl_show():
    props = F.mlr_props('User=moks-runner\nCapabilityBoundingSet=\nExecStart={ path=/usr/bin/python3 ; argv[]=a=b }\n')
    assert props == {'User': 'moks-runner', 'CapabilityBoundingSet': '',
                     'ExecStart': '{ path=/usr/bin/python3 ; argv[]=a=b }'}
    assert F.mlr_props('') == {}


@pytest.mark.parametrize('text, usec', [('2s', 2_000_000), ('1.500000s', 1_500_000), ('1s 500ms', 1_500_000),
                                        ('500ms', 500_000), ('infinity', None), ('', None), ('soon', None)])
def test_usec(text, usec):
    assert F.mlr_usec(text) == usec


def test_bytes_are_binary_like_systemd():
    assert F.mlr_bytes('1G') == 2**30 and F.mlr_bytes('1536M') == 1536 * 2**20 and F.mlr_bytes(512) == 512
    with pytest.raises(Exception):
        F.mlr_bytes('1.5G')


LIMITS = {'MemoryHigh': '1G', 'MemoryMax': '1536M', 'CPUQuota': '200%', 'TasksMax': 512}
SLICE = {'LoadState': 'loaded', 'MemoryHigh': str(2**30), 'MemoryMax': str(1536 * 2**20), 'CPUQuotaPerSecUSec': '2s',
         'TasksMax': '512'}


def test_slice_limits_in_force():
    assert F.mlr_slice_mismatches(SLICE, LIMITS) == []
    assert F.mlr_slice_mismatches(dict(SLICE, MemoryMax='infinity', CPUQuotaPerSecUSec='infinity'), LIMITS) == [
        'MemoryMax', 'CPUQuota']
    assert F.mlr_slice_mismatches({}, LIMITS) == list(LIMITS)  # a limit not read is not in force


def test_runner_json_and_redaction():
    assert F.mlr_json('warming up\n{"registered": true}\n') == {'registered': True}
    assert F.mlr_json('not json') == {} and F.mlr_json('[1]') == {}
    text = 'refused jk_live_AbC123xyz and lr_9f8e7d6c5b, kept jk_ and plain words'
    assert F.mlr_redact(text) == 'refused <hidden> and <hidden>, kept jk_ and plain words'


def test_keep_the_newest_releases_and_the_two_in_use():
    releases = [{'path': '/r/%s' % n, 'mtime': t} for n, t in
                [('aaaaaaaaaaaa', 1), ('bbbbbbbbbbbb', 2), ('cccccccccccc', 3), ('dddddddddddd', 4),
                 ('eeeeeeeeeeee', 5)]]
    assert F.mlr_keep(releases, 3, ['/r/eeeeeeeeeeee', '/r/dddddddddddd']) == ['/r/bbbbbbbbbbbb', '/r/aaaaaaaaaaaa']
    # Rolled back to an old release: it stays, however old.
    assert F.mlr_keep(releases, 3, ['/r/aaaaaaaaaaaa']) == ['/r/bbbbbbbbbbbb']


def test_host_facts():
    assert F.mlr_os_release('NAME="Ubuntu"\nVERSION_ID="24.04"\nID=ubuntu\n# x\n') == {
        'NAME': 'Ubuntu', 'VERSION_ID': '24.04', 'ID': 'ubuntu'}
    mem = F.mlr_meminfo('MemTotal:       12000000 kB\nMemAvailable:    8000000 kB\nHugePages_Total:       0\n')
    assert mem == {'MemTotal': 12000000 * 1024, 'MemAvailable': 8000000 * 1024, 'HugePages_Total': 0}
    assert F.mlr_df_avail('    Avail\n123456789\n') == 123456789 and F.mlr_df_avail('df: no such file') == 0


# --- mlr_judge: the checks after an action ---------------------------------------------------------------------------

CFG = {'user': 'moks-runner', 'group': 'moks-runner', 'name': 'linux-lab', 'state_dir': '/var/lib/moks-lab-runner',
       'base_dir': '/opt/moks-lab-runner', 'releases_dir': '/opt/moks-lab-runner/releases',
       'current': '/opt/moks-lab-runner/current', 'config_dir': '/etc/moks-lab-runner',
       'config_file': '/etc/moks-lab-runner/runner.toml', 'credential': '/var/lib/moks-lab-runner/credential',
       'slice': 'moks-lab.slice', 'service_unit': '/etc/systemd/system/moks-lab-runner.service',
       'slice_unit': '/etc/systemd/system/moks-lab.slice', 'memory_high': '1G', 'memory_max': '1536M',
       'cpu_quota': '200%', 'tasks_max': 512, 'desktop_user': 'jithendar'}
DESKTOP = {'exists': True, 'uid': '1000', 'home': '/home/jithendar', 'home_mode': '0750', 'home_owner': 'jithendar',
           'slice': {'MemoryMax': str(10 * 2**30)}}


def d(**kw):
    return dict({'exists': True, 'pw_name': 'root', 'gr_name': 'root', 'mode': '0755', 'woth': False}, **kw)


def healthy(action='status', registered=True, **override):
    paths = {
        CFG['base_dir']: d(), CFG['releases_dir']: d(), CFG['current']: d(islnk=True, mode='0777'),
        CFG['config_dir']: d(gr_name='moks-runner', mode='0750'),
        CFG['config_file']: d(gr_name='moks-runner', mode='0640'),
        CFG['state_dir']: d(pw_name='moks-runner', gr_name='moks-runner', mode='0700'),
        CFG['credential']: d(pw_name='moks-runner', gr_name='moks-runner', mode='0600') if registered
        else {'exists': False},
        CFG['state_dir'] + '/.ssh': {'exists': False}, '/etc/sudoers.d/moks-runner': {'exists': False},
        CFG['service_unit']: d(mode='0644'), CFG['slice_unit']: d(mode='0644'),
    }
    svc = {'LoadState': 'loaded', 'ActiveState': 'active' if registered else 'inactive', 'SubState': 'running',
           'UnitFileState': 'enabled', 'User': 'moks-runner', 'Group': 'moks-runner', 'Slice': 'moks-lab.slice',
           'NoNewPrivileges': 'yes', 'ProtectSystem': 'strict', 'ProtectHome': 'yes', 'PrivateTmp': 'yes',
           'PrivateDevices': 'yes', 'CapabilityBoundingSet': '', 'AmbientCapabilities': '',
           'RestrictAddressFamilies': 'AF_UNIX AF_INET AF_INET6', 'ReadWritePaths': CFG['state_dir'],
           'NRestarts': '0'}
    facts = {
        'action': action, 'cfg': CFG,
        'entry': ['x', '998', '998', 'MOKS Lab runner', CFG['state_dir'], '/usr/sbin/nologin'],
        'id_lines': ['moks-runner', 'L'], 'paths': paths,
        'state': {'account': True, 'group': True, 'installed': True, 'configured': True, 'registered': registered,
                  'paused': False, 'release': '0123456789ab', 'previous': '', 'version': '0.1.0', 'anything': True},
        'svc': svc, 'slice': dict(SLICE), 'sudo': 'User moks-runner is not allowed to run sudo on linux-lab.',
        'status_rc': 0, 'verify': None, 'desktop_before': DESKTOP, 'desktop_after': json.loads(json.dumps(DESKTOP)),
    }
    for key, value in override.items():
        facts[key] = value
    return facts


def failed(rows):
    return [r['name'] for r in rows if not r['ok']]


def test_judge_a_healthy_registered_runner():
    rows = F.mlr_judge(healthy('verify', verify={'rc': 0, 'out': '{}'}))
    assert failed(rows) == []
    names = [r['name'] for r in rows]
    assert 'Runner verify (probes, the site, one heartbeat)' in names
    assert names[-1].startswith('Desktop account jithendar')


def test_judge_install_before_register_waits_for_the_credential():
    rows = F.mlr_judge(healthy('install', registered=False))
    assert failed(rows) == []
    assert any(r['name'] == 'Service waiting for register' for r in rows)
    # register, verify, restart, upgrade and rollback need the registration.
    for action in ('register', 'verify', 'restart', 'upgrade', 'rollback'):
        assert 'Registration' in failed(F.mlr_judge(healthy(action, registered=False))), action


def test_judge_verify_exit_codes():
    rows = F.mlr_judge(healthy('verify', verify={'rc': 3, 'out': 'not registered'}))
    row = next(r for r in rows if r['name'].startswith('Runner verify'))
    assert not row['ok'] and 'not registered' in row['detail']
    rows = F.mlr_judge(healthy('verify', verify={'rc': 1, 'out': 'HTTP 401 for lr_abcdef123456'}))
    row = next(r for r in rows if r['name'].startswith('Runner verify'))
    assert not row['ok'] and 'lr_abcdef' not in row['detail'] and '<hidden>' in row['detail']


@pytest.mark.parametrize('prop, value', [('ProtectHome', 'no'), ('User', 'root'),
                                         ('CapabilityBoundingSet', 'cap_net_raw'), ('NoNewPrivileges', 'no'),
                                         ('RestrictAddressFamilies', ''), ('Slice', 'system.slice'),
                                         ('UnitFileState', 'disabled')])
def test_judge_names_weakened_hardening(prop, value):
    facts = healthy()
    facts['svc'][prop] = value
    assert failed(F.mlr_judge(facts)) == ['Service enabled, hardened, in moks-lab.slice']


def test_judge_account_must_stay_unprivileged():
    for override in ({'id_lines': ['moks-runner sudo', 'L']}, {'id_lines': ['moks-runner', 'P']},
                     {'entry': ['x', '1001', '1001', '', CFG['state_dir'], '/usr/sbin/nologin']},
                     {'entry': ['x', '998', '998', '', CFG['state_dir'], '/bin/bash']}):
        assert failed(F.mlr_judge(healthy(**override)))[0].startswith('Account moks-runner'), override
    facts = healthy(sudo='User moks-runner may run the following commands on linux-lab: (ALL) ALL')
    assert failed(F.mlr_judge(facts)) == ['No sudo rights and no SSH key for moks-runner']


def test_judge_file_modes_from_the_contract():
    facts = healthy()
    facts['paths'][CFG['config_file']]['mode'] = '0644'
    facts['paths'][CFG['credential']]['mode'] = '0640'
    assert failed(F.mlr_judge(facts)) == ['Configuration root:moks-runner 0640, its directory 0750',
                                          'State directory moks-runner 0700, credential 0600']


def test_judge_slice_and_desktop():
    facts = healthy()
    facts['slice']['MemoryMax'] = 'infinity'
    facts['desktop_after']['slice']['MemoryMax'] = 'infinity'
    assert failed(F.mlr_judge(facts)) == ['Slice limits in force (moks-lab.slice)',
                                          'Desktop account jithendar, its home and its slice unchanged']


def test_judge_status_of_nothing_installed_is_a_report_not_a_failure():
    facts = healthy('status', state={'anything': False})
    assert failed(F.mlr_judge(facts)) == []
    assert failed(F.mlr_judge(dict(facts, action='restart'))) == ['Runner installed']


def test_judge_unregister_and_uninstall():
    facts = healthy('unregister', registered=False)
    facts['svc']['ActiveState'] = 'inactive'
    assert failed(F.mlr_judge(facts)) == []
    facts['svc']['ActiveState'] = 'active'
    assert failed(F.mlr_judge(facts)) == ['Service stopped']
    gone = healthy('uninstall', paths={}, svc={'LoadState': 'not-found'},
                   state={'account': False, 'group': False, 'anything': False})
    assert failed(F.mlr_judge(gone)) == []
    left = healthy('uninstall', paths={CFG['state_dir']: d()}, svc={'LoadState': 'not-found'},
                   state={'account': False, 'group': False, 'anything': True})
    assert failed(F.mlr_judge(left)) == ['Runner removed (account, group, code, configuration, state, units)']


# --- Templates -------------------------------------------------------------------------------------------------------

def render(name, **extra):
    jinja2 = pytest.importorskip('jinja2')
    env = jinja2.Environment(undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
    env.filters['to_json'] = json.dumps
    values = dict(DEFAULTS, ansible_managed='Ansible managed')
    values.update(extra)
    # Defaults refer to each other ("{{ runner_state_dir }}/credential"): resolve them as Ansible would.
    for _ in range(5):
        values = {k: env.from_string(v).render(**values) if isinstance(v, str) and '{{' in v
                  and 'lookup(' not in v else v for k, v in values.items()}
        values['runner_argv'] = [env.from_string(a).render(**values) for a in DEFAULTS['runner_argv']]
    return env.from_string((ROLE / 'templates' / name).read_text()).render(**values)


def unit_lines(text):
    return [line for line in text.splitlines() if line and not line.startswith('#')]


SERVICE_RAW = (ROLE / 'templates/moks-lab-runner.service.j2').read_text()
HARDENING = ['NoNewPrivileges=yes', 'ProtectSystem=strict', 'ProtectHome=yes', 'PrivateTmp=yes', 'PrivateDevices=yes',
             'ProtectKernelTunables=yes', 'ProtectKernelModules=yes', 'ProtectKernelLogs=yes',
             'ProtectControlGroups=yes', 'RestrictSUIDSGID=yes', 'LockPersonality=yes', 'RestrictRealtime=yes',
             'SystemCallArchitectures=native', 'CapabilityBoundingSet=', 'AmbientCapabilities=',
             'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6']


def test_service_template_text_is_hardened():
    # Checked on the template itself too, so the suite says so without jinja2 installed.
    for line in HARDENING + ['Restart=on-failure', 'RestartSec=10', 'User={{ runner_user }}',
                             'Slice={{ runner_slice }}',
                             'ConditionPathExists={{ runner_credential }}', 'ReadWritePaths={{ runner_state_dir }}',
                             'ExecStart={{ runner_argv | join(\' \') }} serve']:
        assert '\n' + line + '\n' in SERVICE_RAW, line
    assert 'ReadWritePaths' in SERVICE_RAW and SERVICE_RAW.count('ReadWritePaths=') == 1


def test_service_renders_as_the_contract_says():
    lines = unit_lines(render('moks-lab-runner.service.j2'))
    for line in HARDENING + [
            'ExecStart=/usr/bin/python3 -I /opt/moks-lab-runner/current/moks-lab-runner serve',
            'User=moks-runner', 'Group=moks-runner', 'Slice=moks-lab.slice', 'Restart=on-failure', 'RestartSec=10',
            'ConditionPathExists=/var/lib/moks-lab-runner/credential', 'ReadWritePaths=/var/lib/moks-lab-runner',
            'Environment=MOKS_LAB_RUNNER_CONFIG=/etc/moks-lab-runner/runner.toml', 'WantedBy=multi-user.target']:
        assert line in lines, line
    assert not [line for line in lines if line.startswith(('User=root', 'DynamicUser', 'AmbientCapabilities=CAP',
                                                           'ProtectHome=no', 'ProtectHome=read-only'))]
    assert len(lines) == len(set(lines))


def test_slice_renders_the_role_limits():
    lines = unit_lines(render('moks-lab.slice.j2'))
    for line in ('MemoryHigh=1G', 'MemoryMax=1536M', 'CPUQuota=200%', 'TasksMax=512', '[Slice]'):
        assert line in lines, line
    assert (DEFAULTS['runner_memory_high'], DEFAULTS['runner_memory_max'], DEFAULTS['runner_cpu_quota'],
            DEFAULTS['runner_tasks_max']) == ('1G', '1536M', '200%', 512)
    assert 'MemoryMax=8G' in unit_lines(render('moks-lab.slice.j2', runner_memory_max='8G'))  # overridable


def test_config_renders_valid_toml():
    tomllib = pytest.importorskip('tomllib')
    text = render('runner.toml.j2')
    assert tomllib.loads(text) == {'server_url': 'https://jithendar.com', 'name': 'linux-lab',
                                   'heartbeat_seconds': 30, 'state_dir': '/var/lib/moks-lab-runner'}
    odd = tomllib.loads(render('runner.toml.j2', runner_server_url='https://example.test/a"b\\c'))
    assert odd['server_url'] == 'https://example.test/a"b\\c'  # quoted, never breaks out of the string


def test_config_and_dirs_have_the_contract_modes():
    install = tasks('install.yml')
    by_name = {t['name']: t for t in install}
    conf = by_name['Configuration (root:moks-runner 0640)']['ansible.builtin.template']
    assert (conf['owner'], conf['group'], conf['mode']) == ('root', '{{ runner_group }}', '0640')
    state = by_name['State directory and home (moks-runner 0700)']['ansible.builtin.file']
    assert (state['owner'], state['mode']) == ('{{ runner_user }}', '0700')
    confdir = by_name['Configuration directory (root:moks-runner 0750)']['ansible.builtin.file']
    assert (confdir['owner'], confdir['mode']) == ('root', '0750')
    copy = next(t for t in tasks('release.yml') if 'ansible.builtin.copy' in t)['ansible.builtin.copy']
    assert copy['owner'] == 'root' and copy['group'] == 'root' and 'w' not in copy['mode'].split(',', 1)[1]


# --- Role ------------------------------------------------------------------------------------------------------------

def test_actions_are_the_thirteen_of_the_contract():
    assert DEFAULTS['runner_actions'] == ACTIONS and DEFAULTS['runner_action'] == 'preflight'
    for action in ACTIONS:
        assert (TASKS / (action + '.yml')).is_file(), action
    main = tasks('main.yml')
    that = main[0]['ansible.builtin.assert']['that']
    assert 'runner_action in runner_actions' in that
    assert ("runner_action != 'uninstall' or ansible_check_mode or runner_confirm == 'uninstall moks-lab-runner'"
            in that)
    assert "runner_server_url is match('^https://" in that[1]
    action = next(t for t in main if t.get('ansible.builtin.include_tasks') == '{{ runner_action }}.yml')
    assert action['name'] == '{{ runner_action }}'


def test_release_is_validated_before_anything_changes():
    main = tasks('main.yml')
    check = next(t for t in main if t['name'].startswith('Check the release'))
    assert "runner_release is match('^[0-9a-f]{12}$')" in check['ansible.builtin.assert']['that']
    assert "runner_release | length == 12" in check['ansible.builtin.assert']['that']
    assert check['when'] == "runner_action in ['install', 'upgrade']"
    assert main.index(check) < [t.get('ansible.builtin.include_tasks') for t in main].index('{{ runner_action }}.yml')


def test_account_is_a_locked_system_account_without_groups_or_sudo():
    user = next(t for t in tasks('install.yml') if 'ansible.builtin.user' in t)['ansible.builtin.user']
    assert user['system'] is True and user['shell'] == '/usr/sbin/nologin' and user['password_lock'] is True
    assert user['groups'] == [] and user['append'] is False and user['home'] == '{{ runner_state_dir }}'
    assert user['create_home'] is False
    assert DEFAULTS['runner_user'] == DEFAULTS['runner_group'] == 'moks-runner'
    assert DEFAULTS['runner_state_dir'] == '/var/lib/moks-lab-runner'
    every = '\n'.join(p.read_text() for p in ROLE.rglob('*') if p.is_file() and p.suffix in ('.yml', '.j2', '.py'))
    # The only mention: the checks look for a sudoers file of moks-runner, which must not exist.
    every = every.replace("'/etc/sudoers.d/' + user", '').replace('/etc/sudoers.d/{{ runner_user }}', '')
    assert 'sudoers' not in every
    assert not list(ROLE.rglob('*sudoers*'))


def _task_list(items):
    for task in items or []:
        yield task
        for key in ('block', 'rescue', 'always'):
            yield from _task_list(task.get(key))


@pytest.mark.parametrize('name', ['preflight.yml', 'status.yml', 'state.yml', 'desktop.yml', 'checks.yml', 'report.yml',
                                  'verify-run.yml', 'installed.yml'])
def test_read_only_task_files_change_nothing_on_linux_lab(name):
    for task in _task_list(tasks(name)):
        module = next((m for m in MODIFYING if m in task), None)
        if module:  # only the report, on the machine running Ansible
            assert task.get('delegate_to') == 'localhost' and task.get('become') is False, task['name']
        for module in ('ansible.builtin.command', 'ansible.builtin.shell'):
            if module in task:
                assert task.get('changed_when') is False and task.get('check_mode') is False, task['name']
        assert 'notify' not in task, task['name']
    text = (TASKS / name).read_text()
    for word in ('state: absent', 'state: restarted', 'state: stopped', 'daemon_reload', 'try-restart'):
        assert word not in text, word


def test_runner_commands_run_as_moks_runner_never_root():
    for path in TASKS.glob('*.yml'):
        for task in _task_list(yaml.safe_load(path.read_text())):
            argv = (task.get('ansible.builtin.command') or {}).get('argv') if isinstance(
                task.get('ansible.builtin.command'), dict) else None
            if argv and 'runner_argv' in str(argv):
                assert task.get('become_user') == '{{ runner_user }}', (path.name, task['name'])
                assert task.get('become') is True and task.get('become_method') == 'sudo', (path.name, task['name'])
                assert task['environment'] == {'MOKS_LAB_RUNNER_CONFIG': '{{ runner_config_file }}'}
    assert DEFAULTS['runner_argv'] == ['{{ runner_python }}', '-I', '{{ runner_launcher }}']
    assert DEFAULTS['runner_python'] == '/usr/bin/python3'
    assert DEFAULTS['runner_launcher'] == '{{ runner_current }}/moks-lab-runner'


def test_enrolment_key_is_read_only_in_register_never_logged():
    for path in TASKS.glob('*.yml'):
        if path.name != 'register.yml':
            assert 'MOKS_LAB_RUNNER_ENROLL_KEY' not in path.read_text(), path.name
    assert 'MOKS_LAB_RUNNER_ENROLL_KEY' not in (ROLE / 'defaults/main.yml').read_text()
    register = tasks('register.yml')
    using = [t for t in register if 'MOKS_LAB_RUNNER_ENROLL_KEY' in yaml.safe_dump(t)
             and 'lookup(' in yaml.safe_dump(t)]
    assert len(using) == 2
    for task in using:
        assert task.get('no_log') is True, task['name']
    command = next(t for t in using if 'ansible.builtin.command' in t)
    assert command['ansible.builtin.command']['stdin'] == (
        "{{ lookup('ansible.builtin.env', 'MOKS_LAB_RUNNER_ENROLL_KEY') }}")
    assert command['ansible.builtin.command']['argv'] == "{{ runner_argv + ['register'] }}"
    stop = next(t for t in register if t['name'] == 'Stop without an enrolment key')
    assert 'MOKS_LAB_RUNNER_ENROLL_KEY is empty' in stop['ansible.builtin.assert']['fail_msg']
    names = [t['name'] for t in register]
    assert names.index('Stop without an enrolment key') < names.index(command['name'])
    # What register printed is shown only with keys and credentials cut out.
    failure = next(t for t in register if t['name'] == 'Stop when register failed')
    assert 'mlr_redact' in failure['ansible.builtin.fail']['msg']


def test_register_starts_the_service_and_verifies():
    register = tasks('register.yml')
    assert register[-1]['ansible.builtin.include_tasks'] == 'service.yml'
    service = tasks('service.yml')
    assert service[0]['ansible.builtin.systemd_service']['state'] == 'restarted'
    assert service[-1]['ansible.builtin.include_tasks'] == 'verify-run.yml'


def test_upgrade_switches_back_when_verify_fails():
    upgrade = tasks('upgrade.yml')
    assert [t.get('ansible.builtin.include_tasks') for t in upgrade[:3]] == ['installed.yml', 'release.yml',
                                                                            'service.yml']
    back = next(t for t in upgrade if 'block' in t)
    assert "runner_verify.rc | default(1) != 0" in back['when'][-1] and "'active'" in back['when'][-1]
    files = [t['ansible.builtin.file'] for t in back['block'] if 'ansible.builtin.file' in t]
    assert files[0] == {'src': '{{ runner_old_current }}', 'dest': '{{ runner_current }}', 'state': 'link',
                        'force': True, 'owner': 'root', 'group': 'root'}
    assert back['block'][-2]['ansible.builtin.systemd_service']['state'] == 'restarted'
    assert 'Rolled back to' in back['block'][-1]['ansible.builtin.fail']['msg']
    release = {t['name']: t for t in tasks('release.yml')}
    assert release['Keep the release in use as previous']['ansible.builtin.file']['src'] == '{{ runner_old_current }}'
    assert DEFAULTS['runner_keep_releases'] == 3


def test_rollback_needs_a_previous_release():
    rollback = tasks('rollback.yml')
    check = next(t for t in rollback if t['name'] == 'Stop without a previous release')
    assert 'runner_paths[runner_previous].islnk | default(false)' in check['ansible.builtin.assert']['that']
    names = [t['name'] for t in rollback]
    assert names.index('Stop without a previous release') < names.index('Point current at the previous release')


def test_unregister_accepts_not_registered():
    unregister = tasks('unregister.yml')
    stop = next(t for t in unregister if t['name'] == 'Stop when unregister failed')
    assert 'runner_unregister.rc not in [0, 3]' in stop['when']
    names = [t['name'] for t in unregister]
    assert names.index('Unregister (as moks-runner)') < names.index('Stop the service')


def test_uninstall_removes_only_what_install_created():
    removed = []
    for task in tasks('uninstall.yml'):
        f = task.get('ansible.builtin.file')
        if f and f.get('state') == 'absent':
            removed += task.get('loop') or [f['path']]
    assert removed == ['{{ runner_service }}', '{{ runner_slice }}', '{{ runner_base_dir }}', '{{ runner_config_dir }}',
                       '{{ runner_state_dir }}']
    user = next(t for t in tasks('uninstall.yml') if 'ansible.builtin.user' in t)
    assert user['ansible.builtin.user']['remove'] is False and user['when'] == 'runner_account_is_ours | bool'
    names = [t['name'] for t in tasks('uninstall.yml')]
    assert names.index('Unregister first (best effort)') < names.index('Stop and disable the service')
    first = next(t for t in tasks('uninstall.yml') if t['name'] == 'Unregister first (best effort)')
    assert first['failed_when'] is False


def test_role_never_touches_the_desktop_or_the_other_roles():
    text = all_task_text() + (ROLE / 'handlers/main.yml').read_text()
    code = '\n'.join(line for line in text.splitlines() if not line.lstrip().startswith('#'))
    for forbidden in ('ufw', 'iptables', 'nftables', 'nft', 'xrdp', 'gnome', 'sshd', 'sshd_config', 'reboot',
                      'linux_desktop', 'linux_lab_rdp', 'linux_lab_web', 'moks_lab', 'authorized_key', 'apt',
                      'ansible.builtin.package', '/home', 'user-1000', 'ssh.service'):
        assert not re.search(r'(?<![\w-])' + re.escape(forbidden) + r'(?![\w-])', code), forbidden
    # The desktop account is only read: getent, stat, systemctl show and one test -r as moks-runner.
    desktop = tasks('desktop.yml')
    assert [next(k for k in t if k.startswith('ansible.builtin.')) for t in desktop] == [
        'ansible.builtin.getent', 'ansible.builtin.stat', 'ansible.builtin.command', 'ansible.builtin.set_fact']
    assert DEFAULTS['runner_desktop_user'] == 'jithendar'


def test_playbook_targets_the_one_standalone_host():
    plays = yaml.safe_load((ANSIBLE / 'linux-lab-runner.yml').read_text())
    assert plays[0]['hosts'] == 'localhost'
    checks = plays[0]['tasks'][0]['ansible.builtin.assert']['that']
    assert "groups['all'] | default([]) == [desktop_host]" in checks and plays[0]['vars']['desktop_host'] == 'linux-lab'
    assert plays[1]['hosts'] == 'linux_lab:&linux-lab' and plays[1]['roles'] == ['moks_lab_runner']
    assert plays[1]['become'] is True and plays[1]['any_errors_fatal'] is True
    assert plays[1]['pre_tasks'][0]['ansible.builtin.assert']['that'] == "ansible_play_hosts_all == ['linux-lab']"


# --- Workflow --------------------------------------------------------------------------------------------------------

def test_workflow_is_manual_from_master_in_the_linux_lab_queue():
    assert WORKFLOW['name'] == 'Linux Lab - Runner Management'
    assert set(WORKFLOW[True]) == {'workflow_dispatch'}
    assert WORKFLOW['permissions'] == {'contents': 'read'} and JOB['permissions'] == {'contents': 'read'}
    assert JOB['if'] == "github.ref == 'refs/heads/master'" and JOB['environment'] == 'contabo-k3s'
    assert WORKFLOW['concurrency'] == {'group': 'linux-lab-desktop', 'cancel-in-progress': False}
    text = yaml.safe_dump(STEPS)
    for forbidden in ('terraform', 'aws-actions', 'id-token', 'kubectl', 'reconcile.sh', 'SSH_PRIVATE_KEY }}'):
        assert forbidden not in text.replace('LINUX_LAB_SSH_PRIVATE_KEY }}', ''), forbidden
    runs = '\n'.join(s.get('run', '') for s in STEPS)
    assert set(re.findall(r'[\w./-]+\.yml', runs)) == {'inventory/linux-lab.yml', 'linux-lab-runner.yml'}


def test_workflow_inputs():
    inputs = WORKFLOW[True]['workflow_dispatch']['inputs']
    assert inputs['action']['options'] == ACTIONS and inputs['action']['default'] == 'preflight'
    assert inputs['check_mode']['type'] == 'boolean' and inputs['check_mode']['default'] is True
    assert inputs['moks_cms_ref']['default'] == 'master'
    assert inputs['confirm_uninstall']['default'] == ''


def test_uninstall_needs_its_confirmation_in_the_workflow_too():
    check = STEPS[0]
    assert check['name'] == 'Check the inputs'
    assert ('"$ACTION" == uninstall && "$CONFIRM_UNINSTALL" != "uninstall moks-lab-runner" && "$CHECK_MODE" != true'
            in check['run'])
    assert 'runner_confirm: $confirm' in ansible_step()['run']


def test_enrolment_key_reaches_only_the_register_run():
    assert WORKFLOW_TEXT.count('secrets.MOKS_LAB_RUNNER_ENROLL_KEY') == 1
    holders = [s for s in STEPS if 'MOKS_LAB_RUNNER_ENROLL_KEY' in yaml.safe_dump(s.get('env', {}))]
    assert holders == [ansible_step()]
    assert ansible_step()['env']['MOKS_LAB_RUNNER_ENROLL_KEY'] == (
        "${{ inputs.action == 'register' && secrets.MOKS_LAB_RUNNER_ENROLL_KEY || '' }}")
    assert 'MOKS_LAB_RUNNER_ENROLL_KEY' not in yaml.safe_dump(JOB['env'])
    for s in STEPS:
        assert 'MOKS_LAB_RUNNER_ENROLL_KEY' not in s.get('run', ''), s.get('name')


def test_no_expression_or_secret_in_any_command_and_every_output_filtered():
    for s in STEPS:
        assert '${{' not in s.get('run', ''), s.get('name')
        if 'ansible-playbook' in s.get('run', ''):
            for line in s['run'].replace('\\\n', ' ').splitlines():
                if 'ansible-playbook' in line:
                    assert line.rstrip().endswith('| sed -u -E "$REDACT"'), line
            assert s['env']['LINUX_LAB_HOST'] == '${{ secrets.LINUX_LAB_HOST }}'
    assert not re.search(r'\$\{\{\s*secrets\.', yaml.safe_dump(JOB['env']))
    redact = JOB['env']['REDACT']
    assert redact.startswith(DESKTOP_JOB['env']['REDACT'][:-1]) and '(jk|lr)_' in redact
    summary = step('Summary')
    assert summary['if'] == 'always()' and 'sed -E "$REDACT"' in summary['run']
    last = STEPS[-1]
    assert last['if'] == 'always()' and 'rm -rf ~/.ssh/linux-lab' in last['run'] and '.moks-cms' in last['run']


def test_ssh_and_host_key_handling_is_the_desktop_workflows():
    ours, theirs = step('SSH key and address'), next(s for s in DESKTOP_JOB['steps']
                                                     if s.get('name') == 'SSH key and address')
    assert ours['env'] == theirs['env'] == {'LINUX_LAB_HOST': '${{ secrets.LINUX_LAB_HOST }}',
                                            'LINUX_LAB_SSH_PRIVATE_KEY': '${{ secrets.LINUX_LAB_SSH_PRIVATE_KEY }}',
                                            'LINUX_LAB_SSH_HOST_KEY': '${{ vars.LINUX_LAB_SSH_HOST_KEY }}'}
    for line in ('echo "::add-mask::$LINUX_LAB_HOST"', 'host_key_checking=yes', 'host_key_checking=accept-new',
                 'StrictHostKeyChecking=$host_key_checking -o IdentitiesOnly=yes', 'trusted on first use'):
        assert line in ours['run'], line
    def code(run, report_dir):
        return [line for line in run.replace(report_dir, 'X').splitlines() if not line.lstrip().startswith('#')]
    assert code(ours['run'], 'RUNNER_REPORT_DIR') == code(theirs['run'], 'DESKTOP_REPORT_DIR')


def test_actions_pinned_to_the_desktop_workflows_shas():
    ours = set(re.findall(r'uses: (\S+@[0-9a-f]{40})', WORKFLOW_TEXT))
    theirs = set(re.findall(r'uses: (\S+@[0-9a-f]{40})', DESKTOP_WORKFLOW_TEXT))
    assert ours and ours <= theirs
    assert not re.search(r'uses: \S+@(?![0-9a-f]{40}\b)', WORKFLOW_TEXT)


def test_moks_cms_checkout_for_install_and_upgrade_only():
    checkout = step('Check out moks-cms')
    assert checkout['if'] == "inputs.action == 'install' || inputs.action == 'upgrade'"
    w = checkout['with']
    assert w['repository'] == 'mrjithendar/moks-cms' and w['ref'] == '${{ inputs.moks_cms_ref }}'
    assert w['persist-credentials'] is False and w['sparse-checkout'] == 'lab-runner'
    release = step('The release to install')
    assert release['if'] == checkout['if']
    assert 'rev-parse HEAD | cut -c1-12' in release['run'] and '^[0-9a-f]{12}$' in release['run']
    assert 'RUNNER_SOURCE=$GITHUB_WORKSPACE/.moks-cms/lab-runner' in release['run']
    run = ansible_step()['run']
    assert 'runner_source: $source, runner_release: $release' in run
    assert 'args+=(--check --diff)' in run and '--limit "$TARGET"' in run


def test_server_url_is_a_variable_with_an_https_default():
    env = ansible_step()['env']
    assert env['MOKS_LAB_RUNNER_SERVER_URL'] == '${{ vars.MOKS_LAB_RUNNER_SERVER_URL }}'
    run = ansible_step()['run']
    assert 'server_url="${MOKS_LAB_RUNNER_SERVER_URL:-https://jithendar.com}"' in run
    assert '[[ "$server_url" == https://* ]]' in run
    assert DEFAULTS['runner_server_url'] == 'https://jithendar.com' and DEFAULTS['runner_name'] == 'linux-lab'


def test_preflight_runs_before_install_without_check_mode():
    pre = step('Preflight (read only)')
    assert pre['if'] == "inputs.action == 'install'"
    assert '-e runner_action=preflight' in pre['run'] and '--check' not in pre['run']
    assert STEPS.index(pre) < STEPS.index(ansible_step())


def test_no_address_or_secret_value_in_the_new_files():
    files = [ROOT / '.github/workflows/linux-lab-runner.yml', ROOT / 'docs/linux-lab-runner.md',
             ANSIBLE / 'linux-lab-runner.yml'] + [p for p in ROLE.rglob('*') if p.is_file() and '__pycache__' not in
                                                  str(p)]
    for path in files:
        text = path.read_text()
        assert not re.search(r'\b([0-9]{1,3}\.){3}[0-9]{1,3}\b', text.replace('x.x.x.x', '')), path
        assert not re.search(r'\b(jk|lr)_[A-Za-z0-9]{8,}', text), path
