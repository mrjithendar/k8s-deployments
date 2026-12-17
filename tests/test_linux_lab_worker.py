"""linux-lab as the dedicated, tainted k3s Lab worker (Phase 17.1, Jira KAN-190 and KAN-204, moks-cms decision D-405):
playbook linux-lab-worker.yml, its settings in vars/linux-lab-worker.yml, the workflow "Contabo K3s - Linux Lab Worker
Management", and the guards around it in the cluster's own code: Terraform never takes linux-lab over, a cluster apply
never drains or deletes it, and the desktop playbook knows the mode linux-lab is in."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
K3S = ROOT / 'contabo-k3s'
ANSIBLE = K3S / 'ansible'
TERRAFORM = K3S / 'terraform'
PLAYBOOK_TEXT = (ANSIBLE / 'linux-lab-worker.yml').read_text()
PLAYBOOK = yaml.safe_load(PLAYBOOK_TEXT)
SETTINGS = yaml.safe_load((ANSIBLE / 'vars/linux-lab-worker.yml').read_text())
WORKFLOW_TEXT = (ROOT / '.github/workflows/linux-lab-worker.yml').read_text()
WORKFLOW = yaml.safe_load(WORKFLOW_TEXT)
JOB = WORKFLOW['jobs']['worker']
STEPS = JOB['steps']

ACTIONS = ['preflight', 'plan', 'restart', 'network', 'join', 'configure', 'status', 'verify', 'cordon', 'uncordon', 'drain',
           'upgrade', 'rollback', 'remove']
READ_ONLY = ['preflight', 'plan', 'status', 'verify']
CONFIRMED = ['restart', 'network', 'join', 'drain', 'upgrade', 'rollback', 'remove']


def walk(tasks):
    for task in tasks or []:
        yield task
        for key in ('block', 'rescue', 'always'):
            yield from walk(task.get(key))


def play_tasks(play):
    return list(walk((play.get('pre_tasks') or []) + (play.get('tasks') or []) + (play.get('post_tasks') or [])))


def all_tasks():
    return [task for play in PLAYBOOK for task in play_tasks(play)]


def step(name_part):
    return next(s for s in STEPS if name_part in str(s.get('name', '')))


# --- Settings ---------------------------------------------------------------------------------------------------------

def test_actions_and_their_gates():
    assert SETTINGS['lab_node'] == 'linux-lab'
    assert SETTINGS['lab_action'] == 'preflight'
    assert sorted(SETTINGS['lab_actions']) == sorted(ACTIONS)
    assert SETTINGS['lab_read_only_actions'] == READ_ONLY
    assert SETTINGS['lab_confirmations'] == {a: f'{a} linux-lab' for a in CONFIRMED}
    assert SETTINGS['lab_confirm'] == ''
    # The agent is installed, reconfigured or changed only in dedicated-worker mode.
    assert sorted(SETTINGS['lab_dedicated_actions']) == ['configure', 'join', 'network', 'upgrade']


def test_labels_taint_and_reservations():
    assert SETTINGS['lab_labels'] == {'moks.io/workload': 'lab', 'moks.io/gui': 'true', 'moks.io/platform': 'linux'}
    assert (SETTINGS['lab_taint_key'], SETTINGS['lab_taint_value'], SETTINGS['lab_taint_effect']) == \
        ('moks.io/dedicated', 'lab', 'NoSchedule')
    args = SETTINGS['lab_kubelet_args']
    assert any(a.startswith('system-reserved=') and 'memory=8Gi' in a for a in args)
    assert any(a.startswith('kube-reserved=') for a in args)
    assert any(a.startswith('eviction-hard=') for a in args)
    assert SETTINGS['lab_dropin'].startswith('/etc/rancher/k3s/config.yaml.d/')
    assert SETTINGS['lab_desktop_services'] == ['ssh.service', 'xrdp.service']


# --- Playbook ---------------------------------------------------------------------------------------------------------

def test_plays_and_their_hosts():
    assert [p['hosts'] for p in PLAYBOOK] == ['localhost', 'server', 'linux_lab:&linux-lab', 'server']
    for play in PLAYBOOK:
        assert play['vars_files'] == ['vars/linux-lab-worker.yml']
    # Never a play on the cluster's workers (worker-3 among them) or on every host.
    for play in PLAYBOOK:
        assert not re.search(r'\b(agent|k3s_cluster|all)\b', play['hosts'])
    assert PLAYBOOK[2]['any_errors_fatal'] is True


def test_every_kubectl_command_names_linux_lab():
    commands = [str(t.get('ansible.builtin.command', '')) for t in all_tasks()]
    kubectl = [c for c in commands if 'kubectl' in c]
    assert len(kubectl) >= 8
    for command in kubectl:
        if command.strip().startswith('k3s kubectl get daemonsets'):
            continue
        assert '{{ lab_node }}' in command, command
        assert not re.search(r'\s(-A|--all-namespaces|--all|-l|--selector)\b', command), command
    assert 'kubectl delete node {{ lab_node }}' in PLAYBOOK_TEXT
    assert 'drain {{ lab_node }} --ignore-daemonsets --delete-emptydir-data' in PLAYBOOK_TEXT


def test_the_guards_come_first():
    guards = PLAYBOOK[0]
    assert guards['hosts'] == 'localhost'
    assert all('ansible.builtin.assert' in t for t in guards['tasks'])
    text = yaml.safe_dump(guards)
    assert "lab_node not in groups['k3s_cluster']" in text
    assert "lab_node not in groups['agent']" in text
    assert 'lab_confirmations[lab_action]' in text
    assert 'dedicated-worker' in text
    token = next(t for t in guards['tasks'] if 'K3S_TOKEN' in str(t))
    assert token['no_log'] is True
    assert token['when'] == "lab_action in ['join', 'upgrade']"


def test_the_join_is_over_the_private_network_with_no_public_address():
    args = PLAYBOOK[2]['vars']['lab_agent_args']
    assert '--node-ip={{ lab_private_ip }}' in args
    assert '--node-taint={{ lab_taint_key }}={{ lab_taint_value }}:{{ lab_taint_effect }}' in args
    assert '--node-label=' in args
    assert '--node-external-ip' not in args
    assert '--node-external-ip=' not in PLAYBOOK_TEXT
    agent = next(t for t in all_tasks() if t.get('ansible.builtin.include_role', {}).get('name')
                 == 'k3s.orchestration.k3s_agent')
    assert agent['vars']['api_endpoint'] == '{{ lab_api_ip }}'
    prereq = next(t for t in all_tasks() if t.get('ansible.builtin.include_role', {}).get('name')
                  == 'k3s.orchestration.prereq')
    assert prereq['vars']['manage_firewall'] is False


def test_the_join_stops_on_blockers_and_is_not_repeated():
    join = next(t for t in all_tasks() if t.get('name') == 'Join or upgrade the k3s agent')
    assert "lab_action == 'join' and not (lab_k8s.present and lab_k8s.ready)" in join['when']
    gate = next(t for t in all_tasks() if t.get('name') == 'Nothing stands in the way of the join')
    assert 'lab_blockers' in str(gate['ansible.builtin.assert']['that'])


def test_read_only_actions_change_nothing():
    def leaves(tasks, inherited=''):
        for task in tasks or []:
            when = ' and '.join(w for w in (inherited, str(task.get('when', ''))) if w)
            if any(key in task for key in ('block', 'rescue', 'always')):
                for key in ('block', 'rescue', 'always'):
                    yield from leaves(task.get(key), when)
            else:
                yield task, when
    for play in PLAYBOOK[1:]:
        for task, when in leaves((play.get('pre_tasks') or []) + (play.get('tasks') or [])):
            for module in ('ansible.builtin.copy', 'ansible.builtin.file', 'ansible.builtin.include_role'):
                if module in task and 'lab_report_dir' not in str(task):
                    assert when, f'{task.get("name")} runs for every action'
    # The changing blocks each name their actions; none is a read-only one.
    for name in ('Join or upgrade the k3s agent', 'Uninstall the k3s agent (rollback, remove)',
                 'Private network card and address (network)', 'Fix label and taint drift (configure)'):
        task = next(t for t in all_tasks() if t.get('name') == name)
        for action in READ_ONLY:
            assert f"'{action}'" not in str(task['when'])


def test_the_desktop_stays_up_and_is_never_touched():
    assert 'The desktop is still up' in PLAYBOOK_TEXT
    for forbidden in ('/home/', 'docker.sock', 'privileged', 'NOPASSWD', 'systemctl stop', 'systemctl restart'):
        assert forbidden not in PLAYBOOK_TEXT, forbidden
    for task in all_tasks():  # no service of linux-lab is stopped or restarted by this playbook
        for module in ('ansible.builtin.service', 'ansible.builtin.systemd', 'ansible.builtin.systemd_service'):
            assert module not in task, task.get('name')
    assert not re.search(r'ansible\.builtin\.reboot|shutdown -r', PLAYBOOK_TEXT)
    # The only restarts are Contabo's, for the private network card, behind the restart and network confirms.
    assert PLAYBOOK_TEXT.count('restart-instance.sh') == 2
    network = next(t for t in all_tasks() if t.get('name') == 'Private network card and address (network)')
    assert network['when'] == "lab_action == 'network'"


def test_secrets_stay_out_of_the_log():
    for task in all_tasks():
        if any(key in task for key in ('block', 'rescue', 'always')):
            continue
        text = str(task)
        if 'K3S_TOKEN' in text or 'ufw allow from' in text or 'ufw delete allow' in text:
            assert task.get('no_log') is True or 'include_role' in str(task), task.get('name')
    assert 'regex_replace' in PLAYBOOK_TEXT  # the report masks addresses


# --- The guards, run by Ansible (when it is installed) ---------------------------------------------------------------

ANSIBLE_PLAYBOOK = shutil.which('ansible-playbook')


def run_guards(tmp_path, action, confirm='', mode='standalone', lab_in_cluster=False, token='', known=True):
    inventory = {
        'all': {'hosts': {'localhost': {'ansible_connection': 'local', 'ansible_host': '127.0.0.1',
                                        'ansible_python_interpreter': '{{ ansible_playbook_python }}'}},
                'children': {
            'linux_lab': {'hosts': {'linux-lab': {'ansible_host': '192.0.2.10', 'linux_lab_mode': mode}}},
            'k3s_cluster': {'children': {
                'server': {'hosts': {'master-1': {'ansible_host': '192.0.2.1',
                                                  **({'lab_worker_node_name': 'linux-lab'} if known else {})}}},
                'agent': {'hosts': {'worker-1': {'ansible_host': '192.0.2.2'},
                                    **({'linux-lab': {}} if lab_in_cluster else {})}},
            }},
        }},
    }
    (tmp_path / 'inv.yml').write_text(yaml.safe_dump(inventory))
    env = {**os.environ, 'K3S_TOKEN': token, 'ANSIBLE_NOCOLOR': '1', 'ANSIBLE_RETRY_FILES_ENABLED': '0'}
    extra = json.dumps({'lab_action': action, 'lab_confirm': confirm})
    return subprocess.run([ANSIBLE_PLAYBOOK, '-i', str(tmp_path / 'inv.yml'), 'linux-lab-worker.yml', '--limit',
                           'localhost', '-e', extra], cwd=ANSIBLE, env=env, capture_output=True, text=True,
                          timeout=180)


needs_ansible = pytest.mark.skipif(ANSIBLE_PLAYBOOK is None, reason='ansible-playbook is not installed')


@needs_ansible
@pytest.mark.parametrize('action,confirm,mode,token,ok', [
    ('preflight', '', 'standalone', '', True),
    ('plan', '', 'standalone', '', True),
    ('reboot', '', 'standalone', '', False),
    ('join', 'join linux-lab', 'standalone', 'tok-secret-9', False),  # not in dedicated-worker mode
    ('join', '', 'dedicated-worker', 'tok-secret-9', False),     # no confirm
    ('join', 'join linux-lab', 'dedicated-worker', '', False),   # no token
    ('join', 'join linux-lab', 'dedicated-worker', 'tok-secret-9', True),
    ('remove', 'remove linux-lab', 'dedicated-worker', '', False),  # mode must be back at standalone
    ('remove', 'remove linux-lab', 'standalone', '', True),
    ('cordon', '', 'standalone', '', True),
    ('drain', 'drain linux', 'dedicated-worker', '', False),
    ('restart', '', 'standalone', '', False),                   # no confirm
    ('restart', 'restart linux-lab', 'standalone', '', True),   # either mode
])
def test_guards(tmp_path, action, confirm, mode, token, ok):
    result = run_guards(tmp_path, action, confirm, mode, token=token)
    assert (result.returncode == 0) == ok, result.stdout[-2000:] + result.stderr[-2000:]
    if token:
        assert token not in result.stdout + result.stderr


@needs_ansible
def test_guards_refuse_linux_lab_as_a_managed_node(tmp_path):
    result = run_guards(tmp_path, 'preflight', lab_in_cluster=True)
    assert result.returncode != 0
    assert 'must not be' in result.stdout


@needs_ansible
@pytest.mark.parametrize('action,confirm,mode,ok', [
    ('preflight', '', 'standalone', True),   # read only: reported as a blocker instead
    ('plan', '', 'standalone', True),
    ('cordon', '', 'standalone', False),
    ('network', 'network linux-lab', 'dedicated-worker', False),
    ('restart', 'restart linux-lab', 'standalone', True),    # finds linux-lab in Contabo itself
])
def test_guards_before_terraform_knows_linux_lab(tmp_path, action, confirm, mode, ok):
    result = run_guards(tmp_path, action, confirm, mode, known=False)
    assert (result.returncode == 0) == ok, result.stdout[-2000:] + result.stderr[-2000:]
    if not ok:
        assert 'no lab worker named linux-lab' in result.stdout


def test_the_report_lists_a_lab_worker_terraform_does_not_know():
    blockers = next(t for t in all_tasks() if t.get('name') == 'Blockers and warnings')
    assert "does not know linux-lab yet" in str(blockers)


# --- Workflow ---------------------------------------------------------------------------------------------------------

def test_workflow_is_started_by_hand_on_master_only():
    assert WORKFLOW['name'] == 'Contabo K3s - Linux Lab Worker Management'
    on = WORKFLOW[True] if True in WORKFLOW else WORKFLOW['on']
    assert list(on) == ['workflow_dispatch']
    inputs = on['workflow_dispatch']['inputs']
    assert inputs['action']['default'] == 'preflight'
    assert sorted(inputs['action']['options']) == sorted(ACTIONS)
    assert inputs['confirm']['default'] == ''
    assert JOB['if'] == "github.ref == 'refs/heads/master'"
    assert JOB['environment'] == 'contabo-k3s'
    assert WORKFLOW['permissions'] == {'contents': 'read'}
    assert JOB['permissions'] == {'contents': 'read', 'id-token': 'write'}


def test_workflow_shares_the_clusters_queue():
    assert WORKFLOW['concurrency'] == {'group': 'terraform-contabo-k3s', 'cancel-in-progress': False}
    create = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())
    assert create['concurrency']['group'] == 'terraform-contabo-k3s'


def test_workflow_reads_the_state_only():
    setup = next(s for s in STEPS if s.get('uses') == './.github/actions/contabo-k3s-setup')
    assert setup['with']['state-access'] == 'read'
    assert 'terraform apply' not in WORKFLOW_TEXT and 'terraform destroy' not in WORKFLOW_TEXT
    assert 'reconcile.sh' not in WORKFLOW_TEXT


def test_workflow_secrets_reach_only_the_actions_that_need_them():
    run = step('${{ inputs.action }}')
    env = run['env']
    assert env['K3S_TOKEN'] == "${{ (inputs.action == 'join' || inputs.action == 'upgrade') && secrets.K3S_TOKEN || '' }}"
    for name in ('CNTB_OAUTH2_CLIENT_ID', 'CNTB_OAUTH2_CLIENT_SECRET', 'CNTB_OAUTH2_USER', 'CNTB_OAUTH2_PASS'):
        assert env[name].startswith("${{ (inputs.action == 'restart' || inputs.action == 'network') && secrets.")
    assert WORKFLOW_TEXT.count('secrets.K3S_TOKEN') == 1
    assert 'sed -u -E "$REDACT"' in run['run']
    assert '--arg confirm "$CONFIRM"' in run['run']


def test_workflow_checks_the_confirm_before_anything():
    first = STEPS[0]
    assert first['name'] == 'Check the inputs'
    for action in CONFIRMED:
        assert action in first['run']
    assert '"$ACTION linux-lab"' in first['run']


def test_workflow_linux_lab_ssh_as_the_desktop_workflow_does():
    ssh = step('linux-lab SSH key')
    assert ssh['env']['LINUX_LAB_HOST'] == '${{ secrets.LINUX_LAB_HOST }}'
    assert ssh['env']['LINUX_LAB_SSH_PRIVATE_KEY'] == '${{ secrets.LINUX_LAB_SSH_PRIVATE_KEY }}'
    assert ssh['env']['LINUX_LAB_SSH_HOST_KEY'] == '${{ vars.LINUX_LAB_SSH_HOST_KEY }}'
    assert '::add-mask::$LINUX_LAB_HOST' in ssh['run']
    assert 'IdentityFile ~/.ssh/linux-lab' in ssh['run']
    cleanup = step('Remove the keys')
    assert cleanup['if'] == 'always()'
    assert '~/.ssh/linux-lab' in cleanup['run']


def test_workflow_redacts_addresses_and_ids():
    redact = JOB['env']['REDACT']
    assert r'([0-9]{1,3}\.){3}[0-9]{1,3}' in redact
    assert 'vmi[0-9]+' in redact
    assert r'\[id=[^]]*\]' in redact
    sample = 'ok: [linux-lab] 203.0.113.7 vmi1234567 [id=201234567]'
    out = subprocess.run(['sed', '-E', redact], input=sample, capture_output=True, text=True).stdout
    assert '203.0.113' not in out and 'vmi1234567' not in out and '201234567' not in out


# --- The cluster's own code ---------------------------------------------------------------------------------------------

def test_a_cluster_apply_never_drains_or_deletes_linux_lab():
    drain = (ANSIBLE / 'drain-removed.yml').read_text()
    assert 'moks.io/workload!=lab' in drain
    assert "difference([lab_worker_node_name | default('linux-lab')])" in drain


def test_terraform_never_takes_linux_lab_over():
    tf = (TERRAFORM / 'lab_worker.tf').read_text()
    assert 'data "external" "lab_worker"' in tf
    assert 'discover-lab-worker.sh' in tf
    assert 'resource "contabo_instance"' not in tf
    assert 'matches == "1"' in tf
    tfvars = (TERRAFORM / 'nodes.auto.tfvars').read_text()
    # true only after the owner approves the pull request that turns it on (linux-lab already has the card).
    assert re.search(r'lab_worker\s*=\s*\{[^}]*private_network\s*=\s*(true|false)', tfvars, re.S)
    tests = (TERRAFORM / 'tests/nodes.tftest.hcl').read_text()
    for run in ('lab_worker_outside_the_network', 'lab_worker_in_the_network', 'lab_worker_must_be_unique',
                'lab_worker_is_never_a_managed_node', 'lab_worker_name_must_not_be_taken_over',
                'lab_worker_network_needs_the_network'):
        assert f'run "{run}"' in tests


def test_linux_lab_is_the_dedicated_worker_the_owner_approved():
    inventory = yaml.safe_load((ANSIBLE / 'inventory/linux-lab.yml').read_text())
    assert inventory['all']['children']['linux_lab']['hosts']['linux-lab']['linux_lab_mode'] == 'dedicated-worker'
    desktop = (ANSIBLE / 'linux-lab.yml').read_text()
    assert "linux_lab_mode | default('standalone') == 'dedicated-worker'" in desktop
    preflight = (ANSIBLE / 'roles/linux_desktop/tasks/preflight.yml').read_text()
    assert 'linux_desktop_dedicated_lab_worker' in preflight


def test_the_lab_worker_is_documented():
    doc = (ROOT / 'docs/linux-lab-worker.md').read_text()
    for action in ACTIONS:
        assert f'`{action}`' in doc
    assert 'linux-lab-worker.md' in (ROOT / 'docs/linux-lab-runner.md').read_text()


def test_restart_restarts_once_and_changes_nothing_else():
    block = next(t for t in all_tasks() if t.get('name') == 'Restart linux-lab once through Contabo (restart)')
    assert block['when'] == "lab_action == 'restart'"
    names = [t['name'] for t in block['block']]
    assert names.index('Exactly one running server is linux-lab') < names.index('Restart')
    modules = {m for t in block['block'] for m in t if m.startswith('ansible.builtin.')}
    assert not modules & {'ansible.builtin.copy', 'ansible.builtin.file', 'ansible.builtin.template',
                          'ansible.builtin.apt', 'ansible.builtin.systemd', 'ansible.builtin.lineinfile'}
    restart = next(t for t in block['block'] if t['name'] == 'Restart')
    assert 'restart-instance.sh' in restart['ansible.builtin.command'] and restart['no_log'] is True
    # The changing blocks never run for restart.
    for name in ('Join or upgrade the k3s agent', 'Private network card and address (network)'):
        task = next(t for t in all_tasks() if t.get('name') == name)
        assert "'restart'" not in str(task['when'])


def test_network_reads_the_card_from_the_look_that_ran():
    # A skipped task overwrites its register: the network action failed on 2026-12-17 when the card already had its
    # address and the restart block (with its second look) was skipped.
    play = (ANSIBLE / 'linux-lab-worker.yml').read_text()
    assert play.count('register: lab_card\n') == 1
    assert 'register: lab_card_again' in play
    assert '(lab_card.stdout | from_json).has_ip' not in play
    assert 'lab_card_now.nic' in play
