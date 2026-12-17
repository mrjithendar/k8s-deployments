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


# --- The linux-lab VPS: the same role on a standalone machine outside the cluster ---------------------------------

LAB_TEXT = (ROOT / '.github/workflows/linux-lab-desktop.yml').read_text()
LAB = yaml.safe_load(LAB_TEXT)
LAB_JOB = LAB['jobs']['desktop']


def test_linux_lab_playbook_targets_the_one_standalone_host():
    plays = yaml.safe_load((ANSIBLE / 'linux-lab.yml').read_text())
    assert plays[0]['hosts'] == 'localhost' and plays[0]['vars']['desktop_host'] == 'linux-lab'
    checks = plays[0]['tasks'][0]['ansible.builtin.assert']['that']
    assert "groups['all'] | default([]) == [desktop_host]" in checks
    assert "groups['agent'] | default([]) | length == 0" in checks
    assert plays[1]['hosts'] == 'linux_lab:&linux-lab'
    assert plays[1]['vars']['linux_desktop_kubernetes_node'] is False
    assert plays[1]['roles'] == ['linux_desktop']
    assert plays[1]['pre_tasks'][0]['ansible.builtin.assert']['that'] == "ansible_play_hosts_all == ['linux-lab']"


def test_linux_lab_inventory_has_no_address():
    text = (ANSIBLE / 'inventory/linux-lab.yml').read_text()
    inventory = yaml.safe_load(text)
    host = inventory['all']['children']['linux_lab']['hosts']['linux-lab']
    assert host['ansible_host'] == "{{ lookup('ansible.builtin.env', 'LINUX_LAB_HOST') }}"
    assert not re.search(r'\b([0-9]{1,3}\.){3}[0-9]{1,3}\b', text) and 'vmi' not in text


def test_standalone_mode_leaves_kubernetes_out():
    assert DEFAULTS['linux_desktop_kubernetes_node'] is True
    facts = yaml.safe_load((ROLE / 'tasks/facts.yml').read_text())
    probe = next(t for t in facts if 'kube-probe.py' in str(t.get('ansible.builtin.script', '')))
    assert probe['when'] == 'linux_desktop_kubernetes_node | bool'
    main = (ROLE / 'tasks/main.yml').read_text()
    assert "linux_desktop_kubernetes_node | bool or linux_desktop_action != 'apply-resource-reservations'" in main
    preflight = (ROLE / 'tasks/preflight.yml').read_text()
    assert "if kube and not k8s else []" in preflight
    # A k3s agent stops the standalone desktop's preflight, unless linux-lab is the dedicated Lab worker (D-405).
    assert "if not kube and not linux_desktop_dedicated_lab_worker | bool" in preflight
    assert "and node.services['k3s-agent.service'].ActiveState" in preflight
    assert DEFAULTS['linux_desktop_dedicated_lab_worker'] is False
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    assert health.count('kubernetes: true') == 4
    assert "rejectattr('kubernetes', 'defined')" in health


def test_linux_lab_workflow_is_manual_and_separate_from_the_cluster():
    assert set(LAB[True]) == {'workflow_dispatch'}
    assert LAB['permissions'] == {'contents': 'read'}
    assert LAB_JOB['permissions'] == {'contents': 'read', 'id-token': 'write'}
    assert LAB_JOB['environment'] == 'contabo-k3s' and LAB_JOB['if'] == "github.ref == 'refs/heads/master'"
    assert LAB['concurrency'] == {'group': 'linux-lab-desktop', 'cancel-in-progress': False}
    # AWS only to read the lab proxy's state: one object, read only, for install and configure.
    aws = [s for s in LAB_JOB['steps'] if 'aws-actions' in s.get('uses', '')]
    assert len(aws) == 1 and aws[0]['if'] == "inputs.action == 'install' || inputs.action == 'configure'"
    policy = json.loads(aws[0]['with']['inline-session-policy'])
    assert policy['Statement'] == [{'Effect': 'Allow', 'Action': 's3:GetObject',
                                    'Resource': 'arn:aws:s3:::jithendardharmapuri/terraform/lab-us-proxy.tfstate'}]
    steps = yaml.safe_dump([s for s in LAB_JOB['steps'] if s not in aws])
    for forbidden in ('terraform apply', 'terraform init', 'contabo-k3s-setup', 'aws-actions', ' desktop.yml',
                      'reconcile.sh', 'k3s.orchestration', 'prepare.yml', 'drain', 'aws s3 cp s3://jithendardharmapuri/terraform/contabo'):
        assert forbidden not in steps, forbidden
    runs = '\n'.join(s.get('run', '') for s in LAB_JOB['steps'])
    # Only the linux-lab playbooks, with linux-lab's own inventory.
    assert set(re.findall(r'[\w./-]+\.yml', runs)) == {'inventory/linux-lab.yml', 'linux-lab.yml', 'linux-lab-web.yml',
                                                       'linux-lab-moks.yml', 'linux-lab-rdp.yml'}


def test_linux_lab_workflow_inputs_have_safe_defaults():
    inputs = LAB[True]['workflow_dispatch']['inputs']
    assert inputs['action']['default'] == 'preflight'
    assert inputs['action']['options'] == [a for a in DEFAULTS['linux_desktop_actions']
                                           if a != 'apply-resource-reservations'] + WEB_ACTIONS + MOKS_ACTIONS + [
                                               'rdp-allow']
    assert inputs['target']['options'] == ['linux-lab']
    assert inputs['check_mode']['default'] is True
    assert inputs['install_developer_tools']['default'] is False
    assert 'allow_k3s_agent_restart' not in inputs


def test_linux_lab_workflow_keeps_secrets_out_of_commands_and_logs():
    for s in LAB_JOB['steps']:
        assert '${{' not in s.get('run', ''), s.get('name')
        if 'ansible-playbook' in s.get('run', '') or 'desktop-session-test.sh' in s.get('run', ''):
            assert 'sed -u -E "$REDACT"' in s['run'], s.get('name')
            assert s['env']['LINUX_LAB_HOST'] == '${{ secrets.LINUX_LAB_HOST }}'
            if '--syntax-check' not in s['run']:
                assert '--limit "$TARGET"' in s['run'] or 'desktop-session-test.sh' in s['run']
    assert not re.search(r'\$\{\{\s*secrets\.', yaml.safe_dump(LAB_JOB['env']))
    key = next(s for s in LAB_JOB['steps'] if s.get('name') == 'SSH key and address')
    assert 'echo "::add-mask::$LINUX_LAB_HOST"' in key['run']
    # The host key is public (no address in it), so it is a variable; the rest are secrets.
    assert key['env'] == {'LINUX_LAB_HOST': '${{ secrets.LINUX_LAB_HOST }}',
                          'LINUX_LAB_SSH_PRIVATE_KEY': '${{ secrets.LINUX_LAB_SSH_PRIVATE_KEY }}',
                          'LINUX_LAB_SSH_HOST_KEY': '${{ vars.LINUX_LAB_SSH_HOST_KEY }}'}
    assert 'secrets.SSH_PRIVATE_KEY' not in LAB_TEXT
    last = LAB_JOB['steps'][-1]
    assert last['if'] == 'always()' and 'rm -rf ~/.ssh/linux-lab' in last['run']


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


# Browser access (linux-lab-web.yml, role linux_lab_web): Guacamole and cloudflared on loopback behind Cloudflare Access.
WEB = ANSIBLE / 'roles/linux_lab_web'
WEB_ACTIONS = ['web-install', 'web-status', 'web-remove']
WEB_DEFAULTS = yaml.safe_load((WEB / 'defaults/main.yml').read_text())


def web_step():
    return next(s for s in LAB_JOB['steps'] if 'linux-lab-web.yml --limit' in s.get('run', ''))


def test_web_playbook_targets_the_one_standalone_host():
    plays = yaml.safe_load((ANSIBLE / 'linux-lab-web.yml').read_text())
    lab = yaml.safe_load((ANSIBLE / 'linux-lab.yml').read_text())
    assert plays[0] == lab[0]
    assert plays[1]['hosts'] == 'linux_lab:&linux-lab' and plays[1]['roles'] == ['linux_lab_web']
    assert plays[1]['pre_tasks'] == lab[1]['pre_tasks']


def test_web_services_publish_no_port_and_listen_on_loopback():
    compose = (WEB / 'templates/compose.yaml.j2').read_text()
    assert 'ports:' not in compose and '0.0.0.0' not in compose.replace('unconnected UDP socket on 0.0.0.0', '')
    services = yaml.safe_load(re.sub(r'\{\{[^}]*\}\}', 'X', compose))['services']
    assert set(services) == {'guacd', 'guacamole', 'cloudflared'}
    for service in services.values():
        assert service['network_mode'] == 'host' and service['security_opt'] == ['no-new-privileges:true']
        assert 'privileged' not in service and 'cap_add' not in service
    assert services['guacd']['command'][:2] == ['-b', '127.0.0.1']
    tunnel = services['cloudflared']['command']
    assert tunnel[tunnel.index('--metrics') + 1].startswith('127.0.0.1:')
    assert tunnel[tunnel.index('--protocol') + 1] == 'http2'  # QUIC would hold a UDP socket on every address
    server = (WEB / 'files/server.xml').read_text()
    assert '<Server port="-1"' in server and 'address="127.0.0.1"' in server
    assert server.count('<Connector') == 1 and 'AJP' not in server
    properties = (WEB / 'templates/guacamole.properties.j2').read_text()
    assert 'guacd-hostname: 127.0.0.1' in properties
    mapping = (WEB / 'templates/user-mapping.xml.j2').read_text()
    assert '<param name="hostname">127.0.0.1</param>' in mapping
    assert 'encoding="sha256"' in mapping


def test_web_secrets_stay_in_root_only_files_and_out_of_logs():
    compose = (WEB / 'templates/compose.yaml.j2').read_text()
    assert 'tunnel_token' not in compose and 'TUNNEL_TOKEN' not in compose
    assert 'env_file' in compose
    install = yaml.safe_load((WEB / 'tasks/install.yml').read_text())
    for task in install:
        text = yaml.safe_dump(task)
        if 'tunnel_token' in text or 'password_sha256' in text or 'user-mapping' in text:
            assert task.get('no_log') is True, task['name']
    env_file = next(t for t in install if 'cloudflared.env' in str(t.get('ansible.builtin.template', '')))
    assert env_file['ansible.builtin.template']['mode'] == '0600'
    assert env_file['ansible.builtin.template']['owner'] == 'root'
    step = web_step()
    assert step['env']['LINUX_LAB_TUNNEL_TOKEN'] == (
        "${{ inputs.action == 'web-install' && secrets.LINUX_LAB_TUNNEL_TOKEN || '' }}")
    assert step['env']['DESKTOP_WEB_PASSWORD_SHA256'] == (
        "${{ inputs.action == 'web-install' && secrets.DESKTOP_WEB_PASSWORD_SHA256 || '' }}")
    assert LAB_TEXT.count('secrets.LINUX_LAB_TUNNEL_TOKEN') == 1
    assert LAB_TEXT.count('secrets.DESKTOP_WEB_PASSWORD_SHA256') == 1


def test_web_actions_run_only_the_web_playbook():
    desktop = next(s for s in LAB_JOB['steps'] if 'linux_desktop_action: $action' in s.get('run', ''))
    assert desktop['if'] == ("inputs.action != 'preflight' && inputs.action != 'rdp-allow' &&"
                             " !startsWith(inputs.action, 'web-') && !startsWith(inputs.action, 'moks-lab-')")
    step = web_step()
    # rotate-password runs it too, as web-password: only the browser login's password changes.
    assert step['if'] == "startsWith(inputs.action, 'web-') || inputs.action == 'rotate-password'"
    assert '[[ "$action" == rotate-password ]] && action=web-password' in step['run']
    assert 'linux-lab-web.yml --limit "$TARGET"' in step['run'] and ' linux-lab.yml' not in step['run']
    assert 'args+=(--check --diff)' in step['run']
    main = yaml.safe_load((WEB / 'tasks/main.yml').read_text())
    assert main[0]['ansible.builtin.assert']['that'][0] == "linux_lab_web_action in " + str(WEB_ACTIONS + ['web-password'])
    assert WEB_DEFAULTS['linux_lab_web_action'] == 'web-status'


def test_web_remove_needs_its_own_confirmation_and_purges_only_what_it_installed():
    check = LAB_JOB['steps'][0]['run']
    assert '"$ACTION" == web-remove && "$CONFIRM_UNINSTALL" != "web-remove $TARGET"' in check
    main = (WEB / 'tasks/main.yml').read_text()
    assert "linux_lab_web_confirm_remove == 'web-remove ' ~ inventory_hostname" in main
    remove = (WEB / 'tasks/remove.yml').read_text()
    assert 'autoremove: false' in remove and 'autoremove: true' not in remove
    assert 'linux_lab_web_state_dir }}/installed-packages' in remove
    install = (WEB / 'tasks/install.yml').read_text()
    assert 'linux_lab_web_desktop_record' in install


def test_web_install_needs_the_desktop_and_never_touches_the_firewall_or_xrdp():
    text = '\n'.join(p.read_text() for p in (WEB / 'tasks').glob('*.yml'))
    for forbidden in ('ufw', 'iptables', 'nftables', 'xrdp.ini', 'netplan', 'ansible.builtin.reboot', 'sshd'):
        assert forbidden not in text, forbidden


def test_web_check_flags_new_ports_on_the_network_only():
    checks = yaml.safe_load((WEB / 'tasks/checks.yml').read_text())
    judge = next(t for t in checks if t['name'] == 'Judge the checks')['vars']
    loopback, cut = judge['loopback'], judge['proto_port']

    def exposed(lines):
        return sorted({re.sub(cut, ' ', line) for line in lines if not re.search(loopback, line)})

    before = ['tcp 0.0.0.0:22', 'tcp [::]:22', 'udp 127.0.0.54:53', 'tcp 127.0.0.1:3389', 'tcp [::1]:631']
    web = ['tcp 127.0.0.1:8080', 'tcp 127.0.0.1:4822', 'tcp 127.0.0.1:20241']
    assert exposed(before) == ['tcp 22']
    assert exposed(before + web) == ['tcp 22']
    assert exposed(before + ['udp 0.0.0.0:41641', 'tcp *:8080']) == ['tcp 22', 'tcp 8080', 'udp 41641']
    assert "'\\1" not in (WEB / 'tasks/checks.yml').read_text()  # a folded scalar keeps backslashes doubled


# moks-cms lab tests (linux-lab-moks.yml, role moks_lab): a key that runs named tests only, from the k3s nodes only.
MOKS = ANSIBLE / 'roles/moks_lab'
MOKS_ACTIONS = ['moks-lab-install', 'moks-lab-status', 'moks-lab-remove']
_mspec = importlib.util.spec_from_file_location('moks_lab_filters', MOKS / 'filter_plugins/moks_lab.py')
M = importlib.util.module_from_spec(_mspec)
_mspec.loader.exec_module(M)


def test_moks_lab_sources_are_narrow_and_never_empty():
    assert M.moks_lab_sources('192.0.2.2, 192.0.2.1/32,198.51.100.0/24\n2001:db8::1') == [
        '192.0.2.1', '192.0.2.2', '198.51.100.0/24', '2001:db8::1']
    for bad in ('', ' , ', '0.0.0.0/0', '10.0.0.0/8', '192.0.2.0/23', '2001:db8::/48', 'linux-lab', '192.0.2.1/24',
                '192.0.2.1 192.0.2.2', '"x"'):
        with pytest.raises(Exception):
            M.moks_lab_sources(bad)


def test_moks_lab_key_is_one_plain_key_line():
    assert M.moks_lab_key('ssh-ed25519 AAAAC3Nz me@mac\n') == 'ssh-ed25519 AAAAC3Nz'
    for bad in ('', 'command="sh" ssh-ed25519 AAAA', 'ssh-ed25519 AAAA\nssh-ed25519 AAAB', 'ssh-dss AAAA', 'ssh-ed25519 x'):
        with pytest.raises(Exception):
            M.moks_lab_key(bad)


def test_moks_lab_key_line_restricts_and_forces_the_runner():
    keys = (MOKS / 'templates/moks-lab.keys.j2').read_text()
    assert ('restrict,from="{{ moks_lab_sources | join(\',\') }}",command="{{ moks_lab_runner }}" '
            '{{ moks_lab_key_line }} moks-lab') in keys
    sshd = (MOKS / 'templates/sshd-moks-lab.conf.j2').read_text()
    assert '\nMatch User {{ moks_lab_user }}\n' in sshd
    for line in ('ForceCommand {{ moks_lab_runner }}', 'PermitTTY no',
                 'AllowTcpForwarding no', 'PermitOpen none', 'AllowAgentForwarding no', 'PasswordAuthentication no',
                 'AuthenticationMethods publickey', 'X11Forwarding no', 'PermitTunnel no'):
        assert '\n  ' + line + '\n' in sshd, line
    defaults = yaml.safe_load((MOKS / 'defaults/main.yml').read_text())
    # Sorts before the desktop's drop-in, so sshd takes these values for moks-lab.
    assert Path(defaults['moks_lab_sshd_dropin']).name < '50-linux-desktop.conf'
    install = yaml.safe_load((MOKS / 'tasks/install.yml').read_text())
    account = next(t for t in install if 'ansible.builtin.user' in t)['ansible.builtin.user']
    assert account['password_lock'] is True and account['groups'] == [] and account['append'] is False
    for task in install:
        if 'moks_lab_ssh_public_key' in str(task) or 'moks-lab.keys' in str(task):
            assert task.get('no_log') is True, task['name']


def test_moks_lab_runner_accepts_only_list_and_named_tests():
    run = (MOKS / 'templates/moks-lab-run.j2').read_text()
    assert 'set -f' in run and 'eval' not in run and 'bash -c' not in run and 'sh -c' not in run
    assert '[[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]' in run
    assert 'env -i PATH=' in run and 'timeout --kill-after=30' in run
    for test in (MOKS / 'files/tests').iterdir():
        assert re.fullmatch(r'[a-z0-9][a-z0-9_-]{0,63}', test.name), test.name
        assert test.stat().st_mode & 0o111, test.name


def test_desktop_role_leaves_moks_lab_alone_on_linux_lab():
    plays = yaml.safe_load((ANSIBLE / 'linux-lab.yml').read_text())
    assert plays[1]['vars']['linux_desktop_moks_lab_external'] is True
    assert DEFAULTS['linux_desktop_moks_lab_external'] is False
    sshd = (ROLE / 'templates/sshd-desktop.conf.j2').read_text()
    assert "'' if linux_desktop_moks_lab_external | bool else ',' ~ linux_desktop_moks_lab_user" in sshd
    users = (ROLE / 'tasks/users.yml').read_text()
    assert users.count('linux_desktop_moks_lab_external') == 3


def test_moks_lab_actions_and_secrets_in_the_workflow():
    step = next(s for s in LAB_JOB['steps'] if s.get('if') == "startsWith(inputs.action, 'moks-lab-')")
    assert 'linux-lab-moks.yml --limit "$TARGET"' in step['run'] and 'args+=(--check --diff)' in step['run']
    assert step['env']['MOKS_LAB_ALLOWED_FROM'] == (
        "${{ inputs.action == 'moks-lab-install' && secrets.MOKS_LAB_ALLOWED_FROM || '' }}")
    assert 'MOKS_LAB_SSH_PRIVATE_KEY' not in LAB_TEXT  # the linux-lab job never sees the private key
    assert '"$ACTION" == moks-lab-remove && "$CONFIRM_UNINSTALL" != "moks-lab-remove $TARGET"' in LAB_JOB['steps'][0]['run']
    main = yaml.safe_load((MOKS / 'tasks/main.yml').read_text())
    assert main[0]['ansible.builtin.assert']['that'][0] == 'moks_lab_action in ' + str(MOKS_ACTIONS)
    text = '\n'.join(p.read_text() for p in (MOKS / 'tasks').glob('*.yml'))
    for forbidden in ('ufw', 'iptables', 'nftables', 'xrdp', 'reboot', '50-linux-desktop'):
        assert forbidden not in text, forbidden


def test_lab_secrets_writes_the_linux_lab_ssh_secret_from_secrets_only():
    text = (ROOT / '.github/workflows/lab-secrets.yml').read_text()
    assert 'kubectl -n jithendar create secret generic linux-lab-ssh' in text
    assert '--from-file=id_ed25519=<(printf' in text and 'does not match variable MOKS_LAB_SSH_PUBLIC_KEY' in text
    assert not re.search(r'\b([0-9]{1,3}\.){3}[0-9]{1,3}\b', text.replace('x.x.x.x', ''))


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


def test_browser_rdp_connection_is_light():
    mapping = (WEB / 'templates/user-mapping.xml.j2').read_text()
    defaults = yaml.safe_load((WEB / 'defaults/main.yml').read_text())
    assert defaults['linux_lab_web_rdp_color_depth'] == 16
    assert '<param name="color-depth">{{ linux_lab_web_rdp_color_depth }}</param>' in mapping
    for extra in ('wallpaper', 'theming', 'font-smoothing', 'full-window-drag', 'desktop-composition',
                  'menu-animations'):
        assert f'<param name="enable-{extra}">false</param>' in mapping


# --- Direct RDP from the allow-list (linux-lab-rdp.yml, role linux_lab_rdp) -------------------------------------------

RDP = ANSIBLE / 'roles/linux_lab_rdp'
_rdp_spec = importlib.util.spec_from_file_location('linux_lab_rdp_filters', RDP / 'filter_plugins/linux_lab_rdp.py')
RDP_F = importlib.util.module_from_spec(_rdp_spec)
_rdp_spec.loader.exec_module(RDP_F)


def rdp_step():
    return next(s for s in LAB_JOB['steps'] if s.get('if') == "inputs.action == 'rdp-allow'")


def test_rdp_allow_list_is_parsed_merged_and_sorted():
    assert RDP_F.rdp_allow_list('') == []
    assert RDP_F.rdp_allow_list(' 203.0.113.7, 198.51.100.0/24\n198.51.100.9 203.0.113.7/32 ') == [
        '198.51.100.0/24', '203.0.113.7/32']
    assert RDP_F.rdp_allow_list('192.0.2.1/23') == ['192.0.2.0/23']  # host bits dropped


@pytest.mark.parametrize('text, error', [
    ('0.0.0.0/0', 'wider than /16'),
    ('10.0.0.0/8', 'wider than /16'),
    ('203.0.113.7, 2001:db8::1', 'entry 2 is IPv6'),
    ('203.0.113.7;rm', 'entry 1 is not an IPv4'),
    ('0.0.0.0', 'not a usable address'),
    ('127.0.0.1', 'not a usable address'),
    (','.join(f'203.0.{i // 250}.{i % 250 + 1}' for i in range(201)), 'at most 200'),
])
def test_rdp_allow_list_refuses_what_would_open_too_much(text, error):
    with pytest.raises(ValueError, match=error):
        RDP_F.rdp_allow_list(text)
    result = RDP_F.rdp_allow_check(text)
    assert result['ok'] is False and error.split()[0] in result['error']
    assert '203.0.113' not in result['error'] and '2001' not in result['error']  # positions, never addresses


def test_rdp_playbook_targets_the_one_standalone_host():
    plays = yaml.safe_load((ANSIBLE / 'linux-lab-rdp.yml').read_text())
    assert plays[0]['hosts'] == 'localhost'
    assert "groups['all'] | default([]) == [desktop_host]" in plays[0]['tasks'][0]['ansible.builtin.assert']['that']
    assert plays[1]['hosts'] == 'linux_lab:&linux-lab' and plays[1]['roles'] == ['linux_lab_rdp']


def test_rdp_firewall_drops_every_other_source_and_keeps_loopback():
    nft = (RDP / 'templates/rdp-firewall.nft.j2').read_text()
    assert 'policy accept;' in nft  # only port 3389 is this table's business
    rules = [line.strip() for line in nft.splitlines() if 'dport' in line]
    assert rules == ['iifname "lo" tcp dport {{ linux_lab_rdp_port }} accept',
                     'ip saddr @allowed tcp dport {{ linux_lab_rdp_port }} accept',
                     'tcp dport {{ linux_lab_rdp_port }} counter drop']
    assert 'delete table inet {{ linux_lab_rdp_nft_table }}' in nft  # replaces its own table, nothing else
    assert 'flush ruleset' not in nft


def test_rdp_socket_never_listens_without_the_firewall():
    socket = (RDP / 'templates/linux-lab-rdp.socket.j2').read_text()
    assert 'BindsTo={{ linux_lab_rdp_firewall_unit }}' in socket and 'After={{ linux_lab_rdp_firewall_unit }}' in socket
    assert 'ListenStream={{ linux_lab_rdp_public_address }}:{{ linux_lab_rdp_port }}' in socket
    service = (RDP / 'templates/linux-lab-rdp.service.j2').read_text()
    assert 'systemd-socket-proxyd' in service and '{{ linux_lab_rdp_backend }}' in service
    assert 'DynamicUser=yes' in service
    defaults = yaml.safe_load((RDP / 'defaults/main.yml').read_text())
    assert defaults['linux_lab_rdp_backend'].startswith('127.0.0.1:')
    opening = yaml.safe_load((RDP / 'tasks/open.yml').read_text())
    names = [t['name'] for t in opening]
    assert names.index('Load the allow-list') < names.index('The allow-list is in force') < names.index(
        'Public RDP socket')
    for task in opening:
        text = yaml.safe_dump(task)
        if 'rdp-firewall' in text or 'linux_lab_rdp_address' in text or 'public_address' in text and 'set_fact' in text:
            assert task.get('no_log') is True, task['name']


def test_rdp_role_leaves_ufw_and_other_rules_alone():
    tasks = '\n'.join(p.read_text() for p in (RDP / 'tasks').glob('*.yml'))
    assert 'ufw' not in tasks and 'iptables' not in tasks and 'flush ruleset' not in tasks
    assert 'nftables.service' not in tasks and '/etc/nftables.conf' not in tasks
    assert 'autoremove' not in tasks


def test_rdp_action_reads_the_file_and_no_diff():
    step = rdp_step()
    assert step['env'] == {'LINUX_LAB_HOST': '${{ secrets.LINUX_LAB_HOST }}'}
    assert 'linux-lab-rdp.yml --limit "$TARGET"' in step['run'] and '--diff' not in step['run']
    assert 'sed -u -E "$REDACT"' in step['run']


REPO = Path(__file__).parents[1]
ALLOW_FILE = REPO / 'linux-lab/rdp-allowed-ips.txt'


def test_rdp_allow_list_lives_in_the_repository_not_in_a_variable_or_secret():
    for workflow in ('linux-lab-desktop.yml', 'linux-lab-rdp-allowlist.yml'):
        assert 'LINUX_LAB_RDP_ALLOWED_FROM' not in (REPO / '.github/workflows' / workflow).read_text()
    defaults = yaml.safe_load((RDP / 'defaults/main.yml').read_text())
    assert defaults['linux_lab_rdp_allow_file'] == '{{ playbook_dir }}/../../linux-lab/rdp-allowed-ips.txt'
    assert (ANSIBLE / '../../linux-lab/rdp-allowed-ips.txt').resolve() == ALLOW_FILE.resolve()
    assert "lookup('ansible.builtin.file', linux_lab_rdp_allow_file)" in defaults['linux_lab_rdp_allowed_from']


def test_the_committed_allow_list_is_valid():
    result = RDP_F.rdp_allow_check(ALLOW_FILE.read_text())
    assert result['ok'], result['error']
    assert result['networks']  # direct RDP stays open to someone


def test_rdp_allow_list_file_takes_comments_and_many_entries():
    text = '# whose\n203.0.113.7   # Mac\n\n198.51.100.0/24 # office\n'
    assert RDP_F.rdp_allow_list(text) == ['198.51.100.0/24', '203.0.113.7/32']
    assert len(RDP_F.rdp_allow_list('\n'.join(f'203.0.{i // 250}.{i % 250 + 1}' for i in range(200)))) >= 1
    with pytest.raises(ValueError, match='at most 200'):
        RDP_F.rdp_allow_list('\n'.join(f'203.0.{i // 250}.{i % 250 + 1}' for i in range(201)))


def test_allow_list_change_applies_itself_and_runs_nothing_else():
    workflow = yaml.safe_load((REPO / '.github/workflows/linux-lab-rdp-allowlist.yml').read_text())
    on = workflow[True]
    assert on['push'] == {'branches': ['master'], 'paths': ['linux-lab/rdp-allowed-ips.txt']}
    assert 'workflow_dispatch' in on
    assert workflow['concurrency'] == {'group': 'linux-lab-desktop', 'cancel-in-progress': False}
    job = workflow['jobs']['rdp-allow']
    assert job['environment'] == 'contabo-k3s' and job['if'] == "github.ref == 'refs/heads/master'"
    runs = '\n'.join(step.get('run', '') for step in job['steps'])
    assert 'ansible-playbook "${args[@]}"' in runs and 'linux-lab-rdp.yml --limit "$TARGET"' in runs
    for other in (' linux-lab.yml ', 'linux-lab-web.yml', 'linux-lab-moks.yml', 'terraform', 'docker', 'kubectl'):
        assert other not in runs
    # No other workflow starts for that file: every push or pull_request trigger is limited to other paths.
    for path in (REPO / '.github/workflows').glob('*.yml'):
        if path.name == 'linux-lab-rdp-allowlist.yml':
            continue
        triggers = yaml.safe_load(path.read_text()).get(True) or {}
        if not isinstance(triggers, dict):
            continue
        push = triggers.get('push')
        assert not push or push.get('paths'), path.name
        assert not any(p.startswith('linux-lab/') for p in (push or {}).get('paths', [])), path.name


def test_allow_list_unit_starts_at_boot_without_network_ordering():
    unit = (RDP / 'templates/linux-lab-rdp-firewall.service.j2').read_text()
    assert 'network-pre.target' not in unit.split('[Unit]')[1]
    assert 'DefaultDependencies=no' in unit and 'After=local-fs.target' in unit
    assert 'Before={{ linux_lab_rdp_socket_unit }} sockets.target shutdown.target' in unit
    assert 'WantedBy=sockets.target multi-user.target' in unit
    opening = yaml.safe_load((RDP / 'tasks/open.yml').read_text())
    names = [t['name'] for t in opening]
    assert names.index('Enable the allow-list unit again for its boot targets') < names.index('Load the allow-list')


def test_desktop_checks_accept_the_allow_list_socket_only_on_linux_lab():
    assert DEFAULTS['linux_desktop_rdp_allowlist_proxy'] is False
    assert DEFAULTS['linux_desktop_rdp_security_layer'] == 'negotiate'
    plays = yaml.safe_load((ANSIBLE / 'linux-lab.yml').read_text())
    lab_vars = plays[1]['vars']
    assert lab_vars['linux_desktop_rdp_security_layer'] == 'tls'
    assert 'linux-lab/rdp-allowed-ips.txt' in lab_vars['linux_desktop_rdp_allowlist_proxy']
    assert 'security_layer={{ linux_desktop_rdp_security_layer }}' in (ROLE / 'templates/xrdp.ini.j2').read_text()
    # xrdp itself never leaves loopback for this: the role's own assert on the bind address is unchanged.
    access = (ROLE / 'tasks/remote-access.yml').read_text()
    assert "linux_desktop_rdp_bind_address == '127.0.0.1'" in access


# --- Phase 16 check fixes (Jira KAN-189): checks that could pass on a broken desktop or fail on a working one ---------

@pytest.mark.parametrize('text, usec', [
    ('5s', 5_000_000), ('1.500000s', 1_500_000), ('1s 500ms', 1_500_000), ('500ms', 500_000), ('2min', 120_000_000),
    ('infinity', None), ('', None), ('soon', None),
])
def test_timespan_usec(text, usec):
    assert F.timespan_usec(text) == usec


LAB_SLICE = {'MemoryHigh': str(8 * GiB), 'MemoryMax': str(10 * GiB), 'MemorySwapMax': '0', 'CPUQuotaPerSecUSec': '5s',
             'CPUWeight': '100', 'IOWeight': '100', 'TasksMax': '4096'}
LAB_WANTED = {'MemoryHigh': 8 * GiB, 'MemoryMax': 10 * GiB, 'MemorySwapMax': 0, 'CPUQuota': '500%', 'CPUWeight': 100,
              'IOWeight': 100, 'TasksMax': 4096}


def test_slice_limits_all_in_force():
    assert F.slice_mismatches(LAB_SLICE, LAB_WANTED) == []
    assert F.slice_mismatches({**LAB_SLICE, 'CPUQuotaPerSecUSec': '1.500000s'}, {**LAB_WANTED, 'CPUQuota': '150%'}) == []


@pytest.mark.parametrize('change, wrong', [
    ({'MemoryHigh': 'infinity'}, ['MemoryHigh']),
    ({'CPUQuotaPerSecUSec': 'infinity'}, ['CPUQuota']),
    ({'MemorySwapMax': 'infinity'}, ['MemorySwapMax']),
    ({'CPUWeight': '50', 'IOWeight': '50'}, ['CPUWeight', 'IOWeight']),
])
def test_slice_limit_not_in_force_is_named(change, wrong):
    assert F.slice_mismatches({**LAB_SLICE, **change}, LAB_WANTED) == wrong


def test_slice_limit_the_probe_did_not_read_is_a_mismatch():
    props = dict(LAB_SLICE)
    del props['MemoryHigh']
    assert F.slice_mismatches(props, LAB_WANTED) == ['MemoryHigh']


def test_desktop_health_check_judges_every_limit_the_role_sets():
    health = (ROLE / 'tasks/healthcheck.yml').read_text()
    resources = (ROLE / 'tasks/resources.yml').read_text()
    for name in ('MemoryHigh', 'MemoryMax', 'MemorySwapMax', 'CPUQuota', 'CPUWeight', 'IOWeight', 'TasksMax'):
        assert f'{name}:' in resources, name
        assert f"'{name}':" in health, name
    assert 'MemorySwapMax' in (ROLE / 'files/node-probe.py').read_text()
    assert 'slice_wrong | length == 0' in health


def _web_judge():
    checks = yaml.safe_load((WEB / 'tasks/checks.yml').read_text())
    return next(t for t in checks if t['name'] == 'Judge the checks')['vars']


def test_web_check_treats_scoped_loopback_as_loopback():
    loopback = _web_judge()['loopback']
    for line in ('udp 127.0.0.53%lo:53', 'tcp 127.0.0.54:53', 'tcp [::1]:631', 'tcp [::ffff:127.0.0.1]:8080'):
        assert re.search(loopback, line), line
    for line in ('tcp 0.0.0.0:22', 'tcp [::]:22', 'udp 0.0.0.0%eth0:68', 'tcp *:8080'):
        assert not re.search(loopback, line), line


def test_web_check_needs_every_port_not_three_sockets():
    judge = _web_judge()
    assert 'web_ports_up | length == web_ports | length' in str(judge) or 'web_ports_up' in judge
    text = (WEB / 'tasks/checks.yml').read_text()
    assert 'web_sockets | length >= 3' not in text
    assert 'web_ports_up | length == web_ports | length' in text
    # The second read waits for the ports instead of judging a list taken while a container still starts.
    checks = yaml.safe_load(text)
    after = next(t for t in checks if t['name'] == 'Listening sockets now (TCP and UDP)')
    assert after['retries'] >= 3 and after['ignore_errors'] is True and 'web-remove' in after['until']


def _run_moks_desktop(tmp_path, listeners, active):
    """Runs the moks-lab "desktop" test with ss and systemctl replaced by fakes."""
    bin_dir = tmp_path / 'bin'
    bin_dir.mkdir()
    (bin_dir / 'ss').write_text('#!/bin/bash\n' + ''.join(
        f'echo "LISTEN 0 4096 {addr} 0.0.0.0:*"\n' for addr in listeners))
    (bin_dir / 'systemctl').write_text(
        '#!/bin/bash\nunit="${@: -1}"\ncase " %s " in *" $unit "*) exit 0;; *) exit 3;; esac\n' % ' '.join(active))
    for f in bin_dir.iterdir():
        f.chmod(0o755)
    import os
    import subprocess
    env = {'PATH': f'{bin_dir}:/usr/bin:/bin'}
    return subprocess.run(['bash', str(MOKS / 'files/tests/desktop')], capture_output=True, text=True, env=env,
                          cwd=tmp_path, check=False)


RUNNING = ['xrdp.service', 'xrdp-sesman.service']
LOCAL = ['127.0.0.1:3389', '0.0.0.0:22', '[::]:22', '127.0.0.53%lo:53']


def test_moks_lab_desktop_test_passes_on_a_private_desktop(tmp_path):
    result = _run_moks_desktop(tmp_path, LOCAL, RUNNING)
    assert result.returncode == 0, result.stdout
    assert 'ok: no RDP port on the network' in result.stdout


def test_moks_lab_desktop_test_accepts_the_allow_list_socket_with_its_firewall(tmp_path):
    socket = ['linux-lab-rdp.socket', 'linux-lab-rdp-firewall.service']
    result = _run_moks_desktop(tmp_path, LOCAL + ['203.0.113.7:3389'], RUNNING + socket)
    assert result.returncode == 0, result.stdout
    assert 'allow-list socket' in result.stdout


@pytest.mark.parametrize('extra, active', [
    (['203.0.113.7:3389'], []),                                     # public RDP, no allow-list socket
    (['203.0.113.7:3389'], ['linux-lab-rdp.socket']),               # socket without its firewall
    (['203.0.113.7:3389', '[::]:3389'], ['linux-lab-rdp.socket', 'linux-lab-rdp-firewall.service']),  # two
    (['0.0.0.0:5901'], []),                                         # VNC on the network
])
def test_moks_lab_desktop_test_fails_on_an_exposed_desktop(tmp_path, extra, active):
    result = _run_moks_desktop(tmp_path, LOCAL + extra, RUNNING + active)
    assert result.returncode == 1, result.stdout
    assert result.stdout.rstrip().endswith('FAIL')


def test_linux_lab_host_key_can_be_pinned_in_both_workflows():
    desktop = (ROOT / '.github/workflows/linux-lab-desktop.yml').read_text()
    secrets = (ROOT / '.github/workflows/lab-secrets.yml').read_text()
    for text in (desktop, secrets):
        assert 'LINUX_LAB_SSH_HOST_KEY: ${{ vars.LINUX_LAB_SSH_HOST_KEY }}' in text
        assert 'trusted on first use' in text  # the warning when it is not pinned
    assert 'StrictHostKeyChecking=$host_key_checking' in desktop and 'host_key_checking=yes' in desktop
    assert 'StrictHostKeyChecking=accept-new -o IdentitiesOnly' not in desktop
    assert 'differs from variable LINUX_LAB_SSH_HOST_KEY; nothing written' in secrets


def test_session_test_cannot_pass_without_a_tunnel_or_a_display():
    script = (ROOT / 'contabo-k3s/desktop-session-test.sh').read_text()
    assert 'did not open within 20 s' in script
    assert '[[ "$first_displays" != 1 ]]' in script
    assert '[[ "$(displays)" != 1 ]]' in script
    assert 'MaxSessions' in script


# The desktop password (one password for the desktop user and the browser login): made by the workflow and kept only
# in the Contabo secret linux-lab-desktop (type password); the workflow passes on hashes, never the password.
LAB_PASSWORD = ROOT / 'contabo-k3s/lab-password.sh'


def password_step():
    return next(s for s in LAB_JOB['steps'] if s.get('name') == 'Passwords (Contabo secrets)')


def test_password_step_reads_the_contabo_secrets_and_passes_on_only_masked_hashes():
    step = password_step()
    names = [s.get('name') for s in LAB_JOB['steps']]
    assert names.index('Passwords (Contabo secrets)') < names.index('Preflight (read only)')
    assert step['if'] == ("contains(fromJSON('[\"install\",\"configure\",\"rotate-password\",\"web-install\"]'),"
                          " inputs.action)")
    assert step['env'] == {'CNTB_OAUTH2_CLIENT_ID': '${{ secrets.CONTABO_CLIENT_ID }}',
                           'CNTB_OAUTH2_CLIENT_SECRET': '${{ secrets.CONTABO_CLIENT_SECRET }}',
                           'CNTB_OAUTH2_USER': '${{ secrets.CONTABO_API_USER }}',
                           'CNTB_OAUTH2_PASS': '${{ secrets.CONTABO_API_PASSWORD }}',
                           'HASH_SECRET_SET': "${{ secrets.DESKTOP_PASSWORD_HASH != '' }}",
                           'DESKTOP_SECRET': "${{ vars.LINUX_LAB_DESKTOP_PASSWORD_SECRET || 'linux-lab-desktop' }}",
                           'UBUNTU_SECRET': "${{ vars.LINUX_LAB_UBUNTU_PASSWORD_SECRET || 'linux-lab-ubuntu' }}"}
    run = step['run']
    # The owner keeps the passwords: the workflow reads them and never rotates one in Contabo.
    assert 'lab-password.sh rotate' not in run and 'lab-password.sh get "$1" "$pw"' in run
    # Only a brand-new machine (install, no old hash, check mode off) gets a password made for it.
    ensure = run.index('lab-password.sh ensure "$DESKTOP_SECRET"')
    assert run.rindex('elif [[ "$ACTION" == install && "$HASH_SECRET_SET" != true && "$CHECK_MODE" != true ]]', 0,
                      ensure) > 0
    # rotate-password stops before any change when a secret is missing; ubuntu's is read for rotate-password only.
    flat = re.sub(r'\s+', ' ', run)
    assert flat.count('does not exist: create it in the Customer Control Panel > Secrets. Nothing was changed." exit 1') == 2
    assert 'if [[ "$ACTION" == rotate-password ]]; then if read_secret "$UBUNTU_SECRET"' in flat
    # Each password, and each hash made from it, is masked before anything else can print it, then deleted.
    for value in ('$(cat "$pw")', '$(cat "$dir/desktop.hash")', '$(cat "$dir/web.sha256")',
                  '$(cat "$dir/ubuntu.hash")'):
        assert f'echo "::add-mask::{value}"' in run
    assert run.index('::add-mask::$(cat "$pw")') < run.index('openssl passwd -6 -stdin < "$pw"')
    assert 'rm -f "$pw"' in run and 'install -d -m 700 "$dir"' in run
    desktop = next(s for s in LAB_JOB['steps'] if 'linux_desktop_action: $action' in s.get('run', ''))
    assert 'lab-passwords/desktop.hash' in desktop['run'] and 'lab-passwords/ubuntu.hash' in desktop['run']
    assert desktop['env']['DESKTOP_PASSWORD_HASH'] == (
        "${{ contains(fromJSON('[\"install\",\"configure\"]'), inputs.action) && secrets.DESKTOP_PASSWORD_HASH || '' }}")
    assert 'lab-passwords/web.sha256' in web_step()['run']
    assert '"$RUNNER_TEMP/lab-passwords"' in LAB_JOB['steps'][-1]['run']


def test_lab_proxy_settings_come_from_its_state_masked_and_are_removed():
    step = next(s for s in LAB_JOB['steps'] if s.get('name') == 'Lab proxy (its Terraform state)')
    run = step['run']
    assert 'aws s3 cp --only-show-errors s3://jithendardharmapuri/terraform/lab-us-proxy.tfstate' in run
    assert 'echo "::add-mask::$value"' in run and '(umask 077; printf' in run and 'rm -f "$dir/state"' in run
    assert run.index('::add-mask::$value') < run.index("printf '%s' \"$value\"")
    desktop = next(s for s in LAB_JOB['steps'] if 'linux_desktop_action: $action' in s.get('run', ''))
    for name in ('LAB_PROXY_SERVER', 'LAB_PROXY_USER', 'LAB_PROXY_PASSWORD'):
        assert f'export {name}' in desktop['run']
    assert '"$RUNNER_TEMP/lab-proxy"' in LAB_JOB['steps'][-1]['run']
    inputs = LAB[True]['workflow_dispatch']['inputs']
    assert inputs['end_desktop_sessions']['default'] is False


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


def test_rotate_password_changes_only_the_browser_login_on_the_web_side():
    task = yaml.safe_load((WEB / 'tasks/password.yml').read_text())
    text = yaml.safe_dump(task)
    for t in task:
        if 'block' in t:
            for inner in t['block']:
                if 'password_sha256' in yaml.safe_dump(inner) or 'user-mapping' in yaml.safe_dump(inner):
                    assert inner.get('no_log') is True, inner['name']
    assert 'restart guacamole' in text and 'cloudflared' not in text and 'compose up' not in text


# --- linux-lab: administrator, passwords, xrdp 0.10, network, lab proxy (2026-12-17) --------------------------------

LINUX_LAB_VARS = next(p for p in yaml.safe_load((ANSIBLE / 'linux-lab.yml').read_text()) if 'roles' in p)['vars']


def test_new_switches_are_off_by_default_and_on_for_linux_lab_only():
    for switch in ('linux_desktop_user_admin', 'linux_desktop_user_sudo_nopasswd', 'linux_desktop_keep_passwords_on_boot',
                   'linux_desktop_xrdp_source', 'linux_desktop_network_tuning', 'linux_desktop_proxy',
                   'linux_desktop_end_sessions_for_xrdp'):
        assert DEFAULTS[switch] is False, switch
    for switch in ('linux_desktop_user_admin', 'linux_desktop_keep_passwords_on_boot', 'linux_desktop_xrdp_source',
                   'linux_desktop_network_tuning', 'linux_desktop_proxy'):
        assert LINUX_LAB_VARS[switch] is True, switch
    assert LINUX_LAB_VARS['linux_desktop_user_sudo_nopasswd'] is False  # sudo asks for jithendar's password
    assert 'sudo' in LINUX_LAB_VARS['linux_desktop_user_admin_groups']
    # Worker 3's playbook keeps none of them.
    worker = (ANSIBLE / 'desktop.yml').read_text()
    for switch in ('linux_desktop_user_admin', 'linux_desktop_xrdp_source', 'linux_desktop_proxy'):
        assert switch not in worker, switch


def test_passwords_never_come_from_the_repository():
    assert DEFAULTS['linux_desktop_system_user'] == 'ubuntu'
    assert DEFAULTS['linux_desktop_system_user_password_hash'] == "{{ lookup('ansible.builtin.env', 'UBUNTU_PASSWORD_HASH') }}"
    for name in ('server', 'user', 'password'):
        assert DEFAULTS[f'linux_desktop_proxy_{name}'] == f"{{{{ lookup('ansible.builtin.env', 'LAB_PROXY_{name.upper()}') }}}}"


def test_xrdp_units_no_longer_tie_sesman_to_xrdp():
    for unit in ('xrdp.service.j2', 'xrdp-sesman.service.j2'):
        text = (ROLE / 'templates' / unit).read_text()
        body = '\n'.join(l for l in text.splitlines() if not l.startswith('#'))
        assert 'BindsTo' not in body and 'StopWhenUnneeded' not in body, unit
        assert '/usr/local/sbin/' in body and '/usr/sbin/' in body  # the built and the packaged xrdp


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


def test_xrdp_release_is_pinned_and_checked():
    assert re.fullmatch(r'[0-9a-f]{64}', DEFAULTS['linux_desktop_xrdp_sha256'])
    assert re.fullmatch(r'[0-9a-f]{64}', DEFAULTS['linux_desktop_xorgxrdp_sha256'])
    assert DEFAULTS['linux_desktop_xrdp_version'].startswith('0.10.')
    script = (ROLE / 'files/xrdp-build.sh').read_text()
    assert 'sha256sum -c' in script and '--enable-x264' in script
    check = yaml.safe_load((ROOT / '.github/workflows/xrdp-build-check.yml').read_text())
    assert 'gpg' in yaml.safe_dump(check) and check['permissions'] == {'contents': 'read'}


def test_xrdp_build_script_refuses_bad_input(tmp_path):
    import subprocess
    script = ROLE / 'files/xrdp-build.sh'
    assert subprocess.run(['bash', '-n', str(script)]).returncode == 0
    assert subprocess.run(['bash', str(script)], capture_output=True).returncode != 0
    env = {'PATH': '/usr/bin:/bin', 'XRDP_VERSION': '0.10.7; rm -rf /', 'XRDP_SHA256': 'a' * 64,
           'XORGXRDP_VERSION': '0.10.5', 'XORGXRDP_SHA256': 'b' * 64}
    res = subprocess.run(['bash', str(script), 'build', str(tmp_path / 'w'), str(tmp_path / 's')], env=env,
                         capture_output=True, text=True)
    assert res.returncode != 0 and 'not a release number' in res.stderr


def test_the_upgrade_waits_for_running_sessions():
    tasks = (ROLE / 'tasks/xrdp-source.yml').read_text()
    assert 'linux_desktop_end_sessions_for_xrdp' in tasks and 'xrdp_sessions' in tasks


def test_proxy_forwarder_listens_on_loopback_and_holds_the_only_copy_of_the_password():
    conf = (ROLE / 'templates/squid-forwarder.conf.j2').read_text()
    assert 'http_port 127.0.0.1:' in conf and 'never_direct allow all' in conf and 'cache_peer' in conf
    proxy = (ROLE / 'tasks/proxy.yml').read_text()
    assert 'squid -k parse' in proxy and 'mode: "0640"' in proxy and 'no_log: true' in proxy
    dconf = re.findall(r"host='([^']*)'", proxy)
    assert set(dconf) <= {'127.0.0.1'}
    assert 'linux_desktop_proxy_password' not in (ROLE / 'templates/startwm.sh.j2').read_text()


def test_xrdp_swap_checks_apt_before_stopping_anything_and_restores_on_failure():
    tasks = yaml.safe_load((ROLE / 'tasks/xrdp-source.yml').read_text())
    build = next(t for t in tasks if str(t.get('name', '')).startswith('Build and install xrdp'))['block']
    names = [t['name'] for t in build]
    swap = next(t for t in build if t['name'].startswith('Swap xrdp'))
    # apt's dry run and its check come before the block that ends sessions and stops xrdp.
    assert names.index('Stop unless apt would remove exactly these') < names.index(swap['name'])
    assert [t['name'] for t in swap['block']][:2] == ['End the running sessions (linux_desktop_end_sessions_for_xrdp)',
                                                       'Stop xrdp']
    assert all('Stop xrdp' != t['name'] for t in build)
    # A failed swap puts Ubuntu's xrdp back and starts it.
    rescue = yaml.safe_dump(swap['rescue'])
    assert 'state: present' in rescue and 'state: started' in rescue and 'xrdp.service' in rescue
    # Xorg's own input drivers may come in when xorgxrdp goes (it provided xorg-input-abi); nothing else may.
    check = next(t for t in build if t['name'] == 'Stop unless apt would remove exactly these')
    assert "reject('match', 'xserver-xorg-input-[a-z0-9.+-]+$')" in check['ansible.builtin.assert']['that'][1]
    sim = ('Inst xserver-xorg-input-libinput (1.4.0 Ubuntu:24.04 [amd64])\nInst xserver-xorg-input-all (1:7.7 Ubuntu [amd64])\n'
           'Remv xorgxrdp [1:0.9.19-1]\nRemv xrdp [0.9.24-4ubuntu0.1]\nInst xserver-xorg-input-wacom (1:1.2.0 Ubuntu [amd64])\n')
    plan = F.apt_simulation(sim, [], [])
    assert plan['removals'] == ['xorgxrdp', 'xrdp'] and plan['upgrades'] == []
    assert all(re.match(r'xserver-xorg-input-[a-z0-9.+-]+$', n) for n in plan['installs'])
