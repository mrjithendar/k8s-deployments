"""The worker desktop (contabo-k3s/ansible/desktop.yml, role linux_desktop, contabo-worker-desktop.yml): the filters
that turn what the node and the Kubernetes API report into the preflight's decisions, and the guards of the playbook
and the workflow (one fixed worker, read-only state, no public RDP, nothing that reconciles the cluster)."""
import importlib.util
from pathlib import Path
import json
import re

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
ANSIBLE = ROOT / 'contabo-k3s/ansible'
ROLE = ANSIBLE / 'roles/linux_desktop'
_spec = importlib.util.spec_from_file_location('linux_desktop_filters', ROLE / 'filter_plugins/linux_desktop.py')
F = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(F)

WORKFLOW_TEXT = (ROOT / '.github/workflows/contabo-worker-desktop.yml').read_text()
WORKFLOW = yaml.safe_load(WORKFLOW_TEXT)
JOB = WORKFLOW['jobs']['desktop']
DEFAULTS = yaml.safe_load((ROLE / 'defaults/main.yml').read_text())
GiB = 2**30


def node(memory='12Gi', allocatable_memory='11Gi', cpu='6', allocatable_cpu='6', ready='True', **conditions):
    return {
        'metadata': {'name': 'worker-3', 'labels': {'kubernetes.io/hostname': 'worker-3'}},
        'spec': {},
        'status': {'conditions': [{'type': 'Ready', 'status': ready}]
                   + [{'type': t, 'status': s} for t, s in conditions.items()],
                   'capacity': {'cpu': cpu, 'memory': memory, 'pods': '110'},
                   'allocatable': {'cpu': allocatable_cpu, 'memory': allocatable_memory, 'pods': '110'}},
    }


def pod(name, cpu='100m', memory='128Mi', phase='Running', ready=True, claims=(), owner='ReplicaSet', init=None):
    return {
        'metadata': {'name': name, 'namespace': 'apps', 'ownerReferences': [{'kind': owner}]},
        'spec': {'containers': [{'resources': {'requests': {'cpu': cpu, 'memory': memory}}}],
                 'initContainers': init or [],
                 'volumes': [{'persistentVolumeClaim': {'claimName': c}} for c in claims]},
        'status': {'phase': phase, 'containerStatuses': [{'ready': ready}]},
    }


# --- Quantities and the node summary -------------------------------------------------------------------------------

@pytest.mark.parametrize('value, expected', [
    ('512Mi', 512 * 2**20), ('5Gi', 5 * GiB), ('250m', 0.25), ('2', 2.0), ('1.5', 1.5), ('2G', 2e9),
    ('', 0.0), (None, 0.0), (3, 3.0),
])
def test_quantity(value, expected):
    assert F.quantity(value) == pytest.approx(expected)


def test_quantity_rejects_nonsense():
    with pytest.raises(ValueError):
        F.quantity('5 apples')


def test_node_summary_counts_requests_state_and_local_volumes():
    pods = {'items': [
        pod('web', cpu='500m', memory='1Gi'),
        pod('db-0', cpu='1', memory='2Gi', owner='StatefulSet', claims=['data-db-0']),
        pod('done', cpu='4', memory='8Gi', phase='Succeeded'),
        pod('broken', ready=False),
        # An init container larger than the running ones counts instead of them.
        pod('migrate', cpu='100m', memory='100Mi', init=[{'resources': {'requests': {'cpu': '2', 'memory': '1Gi'}}}]),
    ]}
    pvs = {'items': [
        {'metadata': {'name': 'pv-local'},
         'spec': {'nodeAffinity': {'required': {'nodeSelectorTerms': [{'matchExpressions': [
             {'key': 'kubernetes.io/hostname', 'operator': 'In', 'values': ['worker-3']}]}]}},
                  'claimRef': {'namespace': 'apps', 'name': 'data-db-0'}, 'capacity': {'storage': '10Gi'}}},
        {'metadata': {'name': 'pv-elsewhere'},
         'spec': {'nodeAffinity': {'required': {'nodeSelectorTerms': [{'matchExpressions': [
             {'key': 'kubernetes.io/hostname', 'operator': 'In', 'values': ['worker-2']}]}]}}}},
    ]}
    s = F.node_summary(node(MemoryPressure='False', DiskPressure='True'), pods, pvs)
    assert s['ready'] and s['pressure'] == ['DiskPressure']
    assert s['pods'] == 4
    assert s['requests']['cpu'] == pytest.approx(0.5 + 1 + 0.1 + 2)
    assert s['requests']['memory'] == pytest.approx(1 * GiB + 2 * GiB + 128 * 2**20 + 1 * GiB)
    assert s['unhealthy_pods'] == ['apps/broken']
    assert [p['name'] for p in s['stateful_pods']] == ['db-0']
    assert [v['claim'] for v in s['local_volumes']] == ['apps/data-db-0']


# --- apt's simulation ----------------------------------------------------------------------------------------------

SIMULATION = """NOTE: This is only a simulation!
Inst libfoo1 (1.0 Ubuntu:24.04/noble [amd64])
Inst systemd [255.4-1ubuntu8] (255.4-1ubuntu8.5 Ubuntu:24.04/noble-updates [amd64])
Inst network-manager (1.46.0 Ubuntu:24.04/noble [amd64])
Remv netplan.io [1.0]
Inst gnome-shell (46.0 Ubuntu:24.04/noble [amd64])
Conf libfoo1 (1.0 Ubuntu:24.04/noble [amd64])
"""


def test_apt_simulation_sorts_and_flags():
    plan = F.apt_simulation(SIMULATION, DEFAULTS['linux_desktop_protected_packages'],
                            DEFAULTS['linux_desktop_forbidden_packages'])
    assert plan['installs'] == ['gnome-shell', 'libfoo1', 'network-manager']
    assert plan['upgrades'] == ['systemd']
    assert plan['removals'] == ['netplan.io']
    assert plan['protected_upgrades'] == ['systemd']
    assert plan['protected_installs'] == ['network-manager']
    assert plan['protected_removals'] == ['netplan.io']
    assert plan['forbidden_installs'] == ['network-manager']


def test_apt_simulation_of_nothing():
    assert F.apt_simulation('', ['systemd'], [])['installs'] == []


def test_the_desktop_packages_bring_no_network_manager_or_second_rdp_server():
    packages = set(DEFAULTS['linux_desktop_packages'])
    assert {'ubuntu-desktop-minimal', 'xrdp', 'xorgxrdp'} <= packages
    assert not packages & set(DEFAULTS['linux_desktop_forbidden_packages'])
    assert {'network-manager', 'gnome-remote-desktop', 'cups', 'avahi-daemon'} <= set(DEFAULTS['linux_desktop_forbidden_packages'])
    for name in ('ubuntu-desktop', 'xfce4', 'kde-plasma-desktop', 'libreoffice', 'gnome-games'):
        assert name not in packages


# --- Listening sockets ---------------------------------------------------------------------------------------------

SS_BEFORE = """tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:*
tcp LISTEN 0 4096 127.0.0.1:10248 0.0.0.0:*
tcp LISTEN 0 4096 *:10250 *:*
udp UNCONN 0 0 10.0.0.5:8472 0.0.0.0:*
"""
SS_AFTER = SS_BEFORE + """tcp LISTEN 0 2 127.0.0.1:3389 0.0.0.0:*
tcp LISTEN 0 2 [::1]:3350 [::]:*
"""


def test_listeners_and_what_is_new_on_the_network():
    before, after = F.listeners(SS_BEFORE), F.listeners(SS_AFTER)
    assert {'proto': 'tcp', 'address': '0.0.0.0', 'port': '10250'} in before
    assert {'proto': 'tcp', 'address': '::1', 'port': '3350'} in after
    assert F.new_exposed(before, after) == []   # RDP on loopback is not on the network
    public = F.listeners(SS_BEFORE + 'tcp LISTEN 0 2 0.0.0.0:3389 0.0.0.0:*\n')
    assert F.new_exposed(before, public) == [{'proto': 'tcp', 'address': '0.0.0.0', 'port': '3389'}]


@pytest.mark.parametrize('address, private', [
    ('10.0.0.5', True), ('192.168.1.2', True), ('172.16.0.1', True), ('100.64.1.1', True), ('fd00::1', True),
    ('127.0.0.1', False), ('0.0.0.0', False), ('8.8.8.8', False), ('2001:db8::1', False), ('nonsense', False),
])
def test_private_address(address, private):
    assert F.private_address(address) is private


# --- The kubelet reservation ---------------------------------------------------------------------------------------

def summary(requests_cpu=1.0, requests_memory=4 * GiB):
    s = F.node_summary(node(), {'items': []}, {'items': []})
    s['requests'] = {'cpu': requests_cpu, 'memory': requests_memory}
    return s


def test_reservation_that_fits():
    plan = F.reservation_plan(summary(), '2', '5Gi', kubepods_memory_bytes=3 * GiB)
    assert plan['ok'], plan['problems']
    assert plan['allocatable_after'] == {'cpu': 4.0, 'memory': 6 * GiB}
    # Capacity minus allocatable (the eviction threshold) is kept back already, and not counted again.
    assert plan['already_kept_back']['memory'] == 1 * GiB


def test_reservation_that_would_starve_the_pods():
    plan = F.reservation_plan(summary(requests_cpu=4.5, requests_memory=7 * GiB), '2', '5Gi',
                              kubepods_memory_bytes=6 * GiB)
    assert not plan['ok']
    assert len(plan['problems']) == 3   # CPU requests, memory requests, memory in use


def test_reservation_replacing_the_one_in_force_is_not_counted_twice():
    s = summary()
    s['allocatable']['memory'] = 6 * GiB   # 5Gi already reserved by this role
    plan = F.reservation_plan(s, '2', '5Gi', previous_cpu='2', previous_memory='5Gi')
    assert plan['allocatable_after']['memory'] == 6 * GiB


# --- Playbook and role guards --------------------------------------------------------------------------------------

def test_playbook_targets_worker_3_alone():
    plays = yaml.safe_load((ANSIBLE / 'desktop.yml').read_text())
    assert plays[0]['hosts'] == 'localhost'
    assert plays[0]['vars']['desktop_host'] == 'worker-3'
    assert plays[1]['hosts'] == 'agent:&worker-3'
    assert plays[1]['roles'] == ['linux_desktop']
    guard = plays[1]['pre_tasks'][0]['ansible.builtin.assert']['that']
    assert guard == "ansible_play_hosts_all == ['worker-3']"


def test_rdp_is_private_by_default():
    assert DEFAULTS['linux_desktop_rdp_bind_address'] == '127.0.0.1'
    assert DEFAULTS['linux_desktop_allow_private_bind'] is False
    xrdp = (ROLE / 'templates/xrdp.ini.j2').read_text()
    assert "port=tcp://{{ '.' if linux_desktop_rdp_bind_address == '127.0.0.1'" in xrdp
    assert '[Xvnc]' not in xrdp and 'libvnc.so' not in xrdp   # no VNC back end
    sesman = (ROLE / 'templates/sesman.ini.j2').read_text()
    for line in ('ListenAddress=127.0.0.1', 'AllowRootLogin=false', 'AlwaysGroupCheck=true', 'KillDisconnected=false'):
        assert line in sesman


def test_role_never_touches_the_firewall_or_the_network_setup():
    tasks = '\n'.join(p.read_text() for p in (ROLE / 'tasks').glob('*.yml'))
    assert 'community.general.ufw' not in tasks and 'ufw allow' not in tasks and 'ufw delete' not in tasks
    assert 'iptables' not in tasks
    assert 'netplan apply' not in tasks and 'dest: /etc/netplan' not in tasks
    assert not re.search(r'autoremove:\s*true', tasks) and 'apt-get autoremove' not in tasks


def test_k3s_agent_restarts_only_in_opt_in_actions():
    for path in (ROLE / 'tasks').glob('*.yml'):
        if 'k3s-agent.service\n        state: restarted' in path.read_text() \
                or 'k3s-agent.service\n            state: restarted' in path.read_text():
            assert path.name in {'reservations.yml', 'uninstall.yml'}, path.name
    uninstall = (ROLE / 'tasks/uninstall.yml').read_text()
    assert 'linux_desktop_allow_k3s_agent_restart | bool' in uninstall
    main = (ROLE / 'tasks/main.yml').read_text()
    assert "linux_desktop_allow_k3s_agent_restart | bool or linux_desktop_action != 'apply-resource-reservations'" in main


def test_password_tasks_are_not_logged():
    users = yaml.safe_load((ROLE / 'tasks/users.yml').read_text())
    for task in users:
        if 'password' in yaml.safe_dump(task.get('ansible.builtin.user', {})) and 'password_lock' not in yaml.safe_dump(task):
            assert task.get('no_log') is True, task['name']
    check = next(t for t in users if t['name'] == 'Check the password hash')
    assert check['no_log'] is True



# --- Found by running the role in a disposable Ubuntu 24.04 container --------------------------------------------

def test_netplan_networkmanager_default_is_diverted_before_the_desktop_packages():
    # ubuntu-settings ships /lib/netplan/00-network-manager-all.yaml: NetworkManager would render every interface at
    # the next netplan apply or reboot, on a server that has no NetworkManager.
    assert '/lib/netplan/00-network-manager-all.yaml' in DEFAULTS['linux_desktop_diverted_files']
    install = (ROLE / 'tasks/install.yml').read_text()
    assert install.index('dpkg-divert --local --rename') < install.index('- name: Install GNOME and xrdp')
    uninstall = (ROLE / 'tasks/uninstall.yml').read_text()
    assert 'dpkg-divert --local --rename --remove' in uninstall
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    assert 'Netplan renderer as before the desktop' in health


def test_gnome_session_is_one_argument_to_xsession():
    # Debian's Xsession takes one argument; two make it fall back to the default session and GNOME never starts.
    startwm = (ROLE / 'templates/startwm.sh.j2').read_text()
    assert 'exec /etc/X11/Xsession "/usr/bin/gnome-session --session=ubuntu"' in startwm


def test_xrdp_can_read_its_tls_key():
    configure = yaml.safe_load((ROLE / 'tasks/configure.yml').read_text())
    task = next(t for t in configure if t['name'] == 'Let xrdp read its TLS key')
    assert task['ansible.builtin.user'] == {'name': 'xrdp', 'groups': ['ssl-cert'], 'append': True}


def test_records_are_one_name_per_line():
    apt_install = (ROLE / 'tasks/apt-install.yml').read_text()
    assert "join('\\n')" not in apt_install and "splitlines" not in apt_install


def test_protected_paths_are_secrets_not_world_listable_directories():
    paths = DEFAULTS['linux_desktop_protected_paths']
    assert '/etc/rancher' not in paths
    assert {'/etc/rancher/k3s/config.yaml', '/etc/systemd/system/k3s-agent.service.env'} <= set(paths)
    assert 'readable by every account' in (ROLE / 'tasks/preflight.yml').read_text()


@pytest.mark.parametrize('address, kind', [
    ('127.0.0.1', 'loopback'), ('::1', 'loopback'), ('10.0.0.5', 'private'), ('100.100.1.2', 'private'),
    ('8.8.8.8', 'public'), ('0.0.0.0', 'all addresses'), ('*', 'all addresses'), ('[::]', 'all addresses'),
])
def test_address_kind(address, kind):
    assert F.address_kind(address) == kind


def test_check_mode_does_not_judge_changes_it_did_not_make():
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    assert "removing: \"{{ linux_desktop_action == 'uninstall' and not ansible_check_mode }}\"" in health


def test_install_dry_run_skips_the_health_checks_of_a_desktop_it_did_not_install():
    main = yaml.safe_load((ROLE / 'tasks/main.yml').read_text())
    install = next(t for t in main if t['name'] == 'Install')
    assert "not ansible_check_mode" in install['when']
    health = next(t for t in main if t['name'] == 'Health checks')
    assert "not (linux_desktop_action == 'install' and ansible_check_mode)" in health['when']

# --- Workflow ------------------------------------------------------------------------------------------------------

def step(name):
    return next(s for s in JOB['steps'] if s.get('name') == name)


def test_workflow_is_manual_from_master_in_the_clusters_queue():
    assert WORKFLOW['name'] == 'Contabo K3s - Worker Desktop Management'
    assert set(WORKFLOW[True]) == {'workflow_dispatch'}
    assert WORKFLOW['permissions'] == {'contents': 'read'}
    assert JOB['permissions'] == {'contents': 'read', 'id-token': 'write'}
    assert JOB['environment'] == 'contabo-k3s' and JOB['if'] == "github.ref == 'refs/heads/master'"
    assert WORKFLOW['concurrency'] == {'group': 'terraform-contabo-k3s', 'cancel-in-progress': False}


def test_workflow_inputs_have_safe_defaults_and_one_target():
    inputs = WORKFLOW[True]['workflow_dispatch']['inputs']
    assert inputs['action']['default'] == 'preflight'
    assert inputs['action']['options'] == DEFAULTS['linux_desktop_actions']
    assert inputs['target']['options'] == ['worker-3']
    assert inputs['check_mode']['default'] is True
    assert inputs['install_developer_tools']['default'] is False
    assert inputs['allow_k3s_agent_restart']['default'] is False
    assert inputs['confirm_uninstall']['default'] == ''


def test_workflow_only_reads_the_state_and_never_reconciles():
    setup = next(s for s in JOB['steps'] if s.get('uses') == './.github/actions/contabo-k3s-setup')
    assert setup['with']['state-access'] == 'read'
    runs = '\n'.join(s.get('run', '') for s in JOB['steps'])
    for forbidden in ('terraform apply', 'terraform destroy', 'terraform plan', 'reconcile.sh', 'k3s.orchestration',
                      'prepare.yml', 'drain'):
        assert forbidden not in runs, forbidden
    assert runs.count('ansible-playbook') == runs.count('desktop.yml')


def test_workflow_checks_the_single_target_before_any_playbook_runs():
    inventory = step('Inventory (read only) and the one target')['run']
    assert '::add-mask::$ip' in inventory
    assert '[[ "$agents" == 1 && "$elsewhere" == 0' in inventory
    names = [s.get('name') for s in JOB['steps']]
    assert names.index('Inventory (read only) and the one target') < names.index('Preflight (read only)')
    for s in JOB['steps']:
        if 'ansible-playbook' in s.get('run', '') and '--list-hosts' not in s['run'] and '--syntax-check' not in s['run']:
            assert '--limit "$TARGET"' in s['run']


def test_workflow_inputs_and_secrets_reach_the_shell_only_through_env():
    for s in JOB['steps']:
        assert '${{' not in s.get('run', ''), s.get('name')
    assert not re.search(r'\$\{\{\s*secrets\.', yaml.safe_dump(JOB['env']))
    action = next(s for s in JOB['steps'] if s.get('name', '').startswith('${{ inputs.action }}'))
    assert 'secrets.DESKTOP_PASSWORD_HASH' in action['env']['DESKTOP_PASSWORD_HASH']


def test_workflow_filters_every_playbook_output_and_cleans_up():
    for s in JOB['steps']:
        if 'ansible-playbook' in s.get('run', '') or 'desktop-session-test.sh' in s.get('run', ''):
            assert 'sed -u -E "$REDACT"' in s['run'], s.get('name')
    last = JOB['steps'][-1]
    assert last['if'] == 'always()' and 'rm -rf ~/.ssh/k3s' in last['run']


def test_check_mode_adds_check_and_diff():
    run = next(s for s in JOB['steps'] if s.get('name', '').startswith('${{ inputs.action }}'))['run']
    assert 'if [[ "$CHECK_MODE" == true ]]; then args+=(--check --diff); fi' in run


def test_summary_skips_missing_reports():
    """A run that stops early has no reports: the summary must not fail on a missing file."""
    steps = {step['name']: step for step in WORKFLOW['jobs']['desktop']['steps'] if 'name' in step}
    assert '[[ -f "$report" ]] || continue' in steps['Summary']['run']


def test_install_checks_the_password_hash_before_the_packages():
    main = yaml.safe_load((ROLE / 'tasks/main.yml').read_text())
    names = [t['name'] for t in main]
    early = names.index('Check the password hash before install changes anything')
    assert early < names.index('Install')
    check = main[early]
    assert check['when'] == "linux_desktop_action == 'install'"
    assert all(task.get('no_log') for task in check['block'] if 'assert' in str(task))


def test_login_test_refreshes_the_runner_package_lists_before_installing_its_tools():
    # Run 49768997620: the runner's lists named a libsndfile1 the mirror had replaced, and apt-get install got a 404.
    lines = [line.strip() for line in (ROOT / 'contabo-k3s/desktop-session-test.sh').read_text().splitlines()]
    install = next(i for i, line in enumerate(lines) if line.startswith('sudo apt-get install'))
    assert any(line.startswith('sudo apt-get update') for line in lines[:install])


# --- One worker, one mode: the role runs on a k3s worker only (the standalone linux-lab mode was removed) ----------

def test_role_always_asks_the_kubernetes_api():
    for gone in ('linux_desktop_kubernetes_node', 'linux_desktop_dedicated_lab_worker', 'linux_desktop_moks_lab_external',
                 'linux_desktop_rdp_allowlist_proxy', 'linux_desktop_xrdp_source', 'linux_desktop_proxy',
                 'linux_desktop_end_sessions_for_xrdp'):
        assert gone not in DEFAULTS, gone
    facts = yaml.safe_load((ROLE / 'tasks/facts.yml').read_text())
    probe = next(t for t in facts if 'kube-probe.py' in str(t.get('ansible.builtin.script', '')))
    assert 'when' not in probe
    preflight = (ROLE / 'tasks/preflight.yml').read_text()
    assert "the Kubernetes API could not be asked about this node: ' ~ linux_desktop_kube_error]\n            if not k8s else []" in preflight
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    assert 'kubernetes: true' not in health and "rejectattr('kubernetes', 'defined')" not in health


def test_no_linux_lab_leftovers_in_the_role():
    for path in ROLE.rglob('*'):
        if path.is_file() and '__pycache__' not in path.parts:
            text = path.read_text().lower()
            for word in ('linux-lab', 'linux_lab', 'lab proxy', 'lab_proxy', 'xrdp-source', 'xrdp-build'):
                assert word not in text, (path, word)


def test_owner_switches_are_off_by_default_and_unused_by_worker_3():
    for switch in ('linux_desktop_user_admin', 'linux_desktop_user_sudo_nopasswd', 'linux_desktop_keep_passwords_on_boot',
                   'linux_desktop_network_tuning'):
        assert DEFAULTS[switch] is False, switch
        assert switch not in (ANSIBLE / 'desktop.yml').read_text(), switch


def test_passwords_never_come_from_the_repository():
    assert DEFAULTS['linux_desktop_system_user'] == 'ubuntu'
    assert DEFAULTS['linux_desktop_system_user_password_hash'] == "{{ lookup('ansible.builtin.env', 'UBUNTU_PASSWORD_HASH') }}"
    assert DEFAULTS['linux_desktop_password_hash'] == "{{ lookup('ansible.builtin.env', 'DESKTOP_PASSWORD_HASH') }}"


def test_xrdp_units_no_longer_tie_sesman_to_xrdp():
    for unit in ('xrdp.service.j2', 'xrdp-sesman.service.j2'):
        text = (ROLE / 'templates' / unit).read_text()
        body = '\n'.join(l for l in text.splitlines() if not l.startswith('#'))
        assert 'BindsTo' not in body and 'StopWhenUnneeded' not in body, unit
        assert '/usr/sbin/' in body and '/usr/local/sbin/' not in body and '{%' not in body, unit


# --- A light desktop over a long link --------------------------------------------------------------------------------

_probe_spec = importlib.util.spec_from_file_location('node_probe', ROLE / 'files/node-probe.py')
PROBE = importlib.util.module_from_spec(_probe_spec)
_probe_spec.loader.exec_module(PROBE)


def test_probe_reads_cgroup_counters_and_pressure():
    assert PROBE.keyed('nr_periods 120\nnr_throttled 7\nthrottled_usec 350000\nbad line here\n') == {
        'nr_periods': 120, 'nr_throttled': 7, 'throttled_usec': 350000}
    psi = 'some avg10=1.50 avg60=0.75 avg300=0.10 total=123\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n'
    assert PROBE.pressure(psi) == {'avg10': 1.5, 'avg60': 0.75}
    assert PROBE.pressure('') is None
    assert PROBE.slice_load('999999') is None  # no such slice: nothing to report, no error


def test_desktop_defaults_are_light():
    assert DEFAULTS['linux_desktop_lightweight'] is True
    dconf = (ROLE / 'templates/dconf-defaults.j2').read_text()
    assert 'enable-animations=false' in dconf
    assert "picture-options='none'" in dconf and "color-shading-type='solid'" in dconf
    assert "disabled-extensions=['ding@rastersoft.com']" in dconf
    headers = re.findall(r'^\[(.+)\]$', dconf, re.M)
    assert len(headers) == len(set(headers))  # one section per schema path


# --- Phase 16 check fixes (Jira KAN-189): checks that could pass on a broken desktop or fail on a working one ---------

@pytest.mark.parametrize('text, usec', [
    ('5s', 5_000_000), ('1.500000s', 1_500_000), ('1s 500ms', 1_500_000), ('500ms', 500_000), ('2min', 120_000_000),
    ('infinity', None), ('', None), ('soon', None),
])
def test_timespan_usec(text, usec):
    assert F.timespan_usec(text) == usec


SLICE = {'MemoryHigh': str(8 * GiB), 'MemoryMax': str(10 * GiB), 'MemorySwapMax': '0', 'CPUQuotaPerSecUSec': '5s',
             'CPUWeight': '100', 'IOWeight': '100', 'TasksMax': '4096'}
WANTED = {'MemoryHigh': 8 * GiB, 'MemoryMax': 10 * GiB, 'MemorySwapMax': 0, 'CPUQuota': '500%', 'CPUWeight': 100,
              'IOWeight': 100, 'TasksMax': 4096}


def test_slice_limits_all_in_force():
    assert F.slice_mismatches(SLICE, WANTED) == []
    assert F.slice_mismatches({**SLICE, 'CPUQuotaPerSecUSec': '1.500000s'}, {**WANTED, 'CPUQuota': '150%'}) == []


@pytest.mark.parametrize('change, wrong', [
    ({'MemoryHigh': 'infinity'}, ['MemoryHigh']),
    ({'CPUQuotaPerSecUSec': 'infinity'}, ['CPUQuota']),
    ({'MemorySwapMax': 'infinity'}, ['MemorySwapMax']),
    ({'CPUWeight': '50', 'IOWeight': '50'}, ['CPUWeight', 'IOWeight']),
])
def test_slice_limit_not_in_force_is_named(change, wrong):
    assert F.slice_mismatches({**SLICE, **change}, WANTED) == wrong


def test_slice_limit_the_probe_did_not_read_is_a_mismatch():
    props = dict(SLICE)
    del props['MemoryHigh']
    assert F.slice_mismatches(props, WANTED) == ['MemoryHigh']


def test_desktop_health_check_judges_every_limit_the_role_sets():
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    resources = (ROLE / 'tasks/resources.yml').read_text()
    for name in ('MemoryHigh', 'MemoryMax', 'MemorySwapMax', 'CPUQuota', 'CPUWeight', 'IOWeight', 'TasksMax'):
        assert f'{name}:' in resources, name
        assert f"'{name}':" in health, name
    assert 'MemorySwapMax' in (ROLE / 'files/node-probe.py').read_text()
    assert 'slice_wrong | length == 0' in health


def test_session_test_cannot_pass_without_a_tunnel_or_a_display():
    script = (ROOT / 'contabo-k3s/desktop-session-test.sh').read_text()
    assert 'did not open within 20 s' in script
    assert '[[ "$first_displays" != 1 ]]' in script
    assert '[[ "$(displays)" != 1 ]]' in script
    assert 'MaxSessions' in script


def test_sudoers_file_is_checked_by_visudo_and_root_only():
    users = (ROLE / 'tasks/users.yml').read_text()
    assert 'validate: /usr/sbin/visudo -cf %s' in users
    assert "mode: '0440'" in users or 'mode: "0440"' in users or 'mode: 0440' in users
    sudoers = (ROLE / 'templates/sudoers-admin.j2').read_text()
    assert "{{ linux_desktop_user }} ALL=(ALL:ALL) {{ 'NOPASSWD: ' if linux_desktop_user_sudo_nopasswd | bool else '' }}ALL" in sudoers


def test_ubuntu_password_and_hashes_are_never_logged():
    users = yaml.safe_load((ROLE / 'tasks/users.yml').read_text())

    def walk(tasks):
        for t in tasks:
            yield t
            for key in ('block', 'rescue', 'always'):
                yield from walk(t.get(key, []))
    for t in walk(users):
        used = {k: v for k, v in t.items() if k not in ('when', 'name', 'block', 'rescue', 'always')}
        if 'linux_desktop_system_user_password_hash' in yaml.safe_dump(used):
            assert t.get('no_log') is True or 'block' in t, t.get('name')


def test_polkit_stops_asking_for_the_locked_ubuntu_password():
    rules = (ROLE / 'templates/polkit-rdp.rules.j2').read_text()
    assert 'org.debian.apt.update-cache' in rules


@pytest.mark.parametrize('modules, expected', [
    (['migrator', 'set_passwords', 'users_groups'], ['migrator', 'users_groups']),
    (['set-passwords', {'ssh': 'once'}], [{'ssh': 'once'}]),
    ([['set_passwords', 'always'], 'growpart'], ['growpart']),
    ([{'name': 'set-passwords', 'frequency': 'always'}, 'growpart'], ['growpart']),
    (None, []),
])
def test_without_module(modules, expected):
    assert F.without_module(modules, 'set_passwords') == expected
    assert F.FilterModule().filters()['ld_without_module'] is F.without_module


# The desktop password generator kept for the worker-4 desktop: Contabo secrets of type password, never printed.
LAB_PASSWORD = ROOT / 'contabo-k3s/lab-password.sh'


def test_lab_password_script_writes_the_value_only_to_a_private_file(tmp_path):
    script = LAB_PASSWORD.read_text()
    assert 'umask 077' in script or 'chmod 600' in script or 'install -m 600' in script
    assert '"type":"password"' in script.replace(' ', '') or 'type: "password"' in script
    # A new password meets Contabo's policy and is never printed.
    import subprocess
    for _ in range(50):
        out = tmp_path / 'pw'
        res = subprocess.run(['bash', str(LAB_PASSWORD), 'new', str(out)], capture_output=True, text=True, check=True)
        value = out.read_text()
        assert res.stdout.strip() == 'generated' and value not in res.stdout + res.stderr
        assert oct(out.stat().st_mode & 0o777) == '0o600'
        assert len(value) == 24 and re.fullmatch(r'[A-Za-z0-9!@#$^&*?_~]+', value)
        assert re.search('[A-Z]', value) and re.search('[a-z]', value)
        assert len(re.findall('[0-9]', value)) >= 3 and len(re.findall('[!@#$^&*?_~]', value)) >= 1
    bad = subprocess.run(['bash', str(LAB_PASSWORD), 'get', 'Bad Name', str(tmp_path / 'x')], capture_output=True)
    assert bad.returncode == 2 and not (tmp_path / 'x').exists()
