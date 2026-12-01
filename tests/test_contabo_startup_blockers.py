"""The k3s server restart loop of 2026-12-01 on Contabo: Gatekeeper's generated ValidatingAdmissionPolicies (failurePolicy
Fail, parameters from the constraints' CRDs, every resource) refused k3s's own CRD updates while the API server started.
Gatekeeper no longer generates them, contabo-k3s/startup-blockers.py finds such policies, and reconcile.sh checks for
them before k3s-ansible restarts the server and checks that the API stays up after."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'contabo-k3s/startup-blockers.py'
EVERYTHING = {'apiGroups': ['*'], 'apiVersions': ['*'], 'operations': ['CREATE', 'UPDATE'], 'resources': ['*'],
              'scope': '*'}
PARAMS = {'apiVersion': 'constraints.gatekeeper.sh/v1beta1', 'kind': 'K8sPSPHostFilesystem'}


def policy(name, rules=(EVERYTHING,), param=PARAMS, fail='Fail', exclude=()):
    spec = {'matchConstraints': {'resourceRules': list(rules)}}
    if fail is not None:
        spec['failurePolicy'] = fail
    if param:
        spec['paramKind'] = param
    if exclude:
        spec['matchConstraints']['excludeResourceRules'] = list(exclude)
    return {'apiVersion': 'admissionregistration.k8s.io/v1', 'kind': 'ValidatingAdmissionPolicy',
            'metadata': {'name': name}, 'spec': spec}


def run(stdin):
    return subprocess.run([sys.executable, '-I', str(SCRIPT)], input=stdin, capture_output=True, text=True, check=False)


def blockers(*policies):
    out = run(json.dumps({'kind': 'List', 'items': list(policies)}))
    assert out.returncode in (0, 1), out.stderr
    names = [line.split(':', 1)[0] for line in out.stdout.splitlines()]
    assert (out.returncode == 1) == bool(names)
    return names


def test_gatekeepers_generated_policy_blocks_the_start():
    assert blockers(policy('gatekeeper-k8spsphostfilesystem')) == ['gatekeeper-k8spsphostfilesystem']


def test_fail_is_the_default_failure_policy():
    assert blockers(policy('no-failure-policy', fail=None)) == ['no-failure-policy']


@pytest.mark.parametrize('rule', [
    {'apiGroups': ['apiextensions.k8s.io'], 'operations': ['UPDATE'], 'resources': ['customresourcedefinitions']},
    {'apiGroups': ['*'], 'operations': ['*'], 'resources': ['*/*'], 'scope': 'Cluster'},
])
def test_any_rule_over_crd_writes_blocks(rule):
    assert blockers(policy('p', rules=[rule])) == ['p']


@pytest.mark.parametrize('kwargs', [
    {'param': None},                                                   # practice-programming's sandbox policies
    {'fail': 'Ignore'},
    {'rules': [{'apiGroups': [''], 'operations': ['CREATE'], 'resources': ['pods']}]},
    {'rules': [{'apiGroups': ['*'], 'operations': ['DELETE'], 'resources': ['*']}]},
    {'rules': [{'apiGroups': ['*'], 'operations': ['*'], 'resources': ['*'], 'scope': 'Namespaced'}]},
    {'exclude': [{'apiGroups': ['apiextensions.k8s.io'], 'operations': ['*'], 'resources': ['customresourcedefinitions']}]},
])
def test_policies_that_cannot_block_the_start(kwargs):
    assert blockers(policy('harmless', **kwargs)) == []


def test_only_the_blocking_ones_are_listed():
    names = blockers(policy('safe-upgrades.gateway.networking.k8s.io', param=None),
                     policy('gatekeeper-k8spspprivilegedcontainer'), policy('ignored', fail='Ignore'))
    assert names == ['gatekeeper-k8spspprivilegedcontainer']


@pytest.mark.parametrize('stdin', ['', 'not json', '{}', '{"items": {}}'])
def test_anything_else_is_an_error(stdin):
    assert run(stdin).returncode == 2


def test_gatekeeper_generates_no_policies():
    values = yaml.safe_load((ROOT / 'deploy/minikube/gatekeeper/values.yaml').read_text())
    assert values['defaultCreateVAPForTemplates'] is False
    assert values['defaultCreateVAPBindingForConstraints'] is False


def test_the_guard_runs_before_the_server_restarts_and_the_ready_check_after():
    lines = [line.strip() for line in (ROOT / 'contabo-k3s/reconcile.sh').read_text().splitlines()]

    def at(pattern):
        return next(i for i, line in enumerate(lines) if re.search(pattern, line))

    guard = at(r'ansible-playbook .* admission-guard\.yml$')
    assert guard < at(r'flannel-backend\.yml --limit server$')
    assert guard < at(r'k3s\.orchestration\.site --limit server$') < at(r'ansible-playbook .* server-ready\.yml$')
    assert at(r'server-ready\.yml$') < at(r'k3s-rejoin\.yml$')


def test_the_guard_removes_the_emergency_file_only_after_reading_the_policies():
    tasks = yaml.safe_load((ROOT / 'contabo-k3s/ansible/admission-guard.yml').read_text())[0]['tasks']
    check = next(t for t in tasks if 'ansible.builtin.script' in t)
    # The script reads the policies itself on the server: JSON passed through Ansible's templating becomes a dict.
    assert check['ansible.builtin.script'] == '../startup-blockers.py --kubectl k3s kubectl'
    assert check['failed_when'] == 'blockers.rc not in [0, 1, 3]'
    remove = next(t for t in tasks if 'ansible.builtin.file' in t)
    assert remove['ansible.builtin.file'] == {'path': '{{ no_vap_file }}', 'state': 'absent'}
    assert remove['when'] == 'blockers.rc == 0'
    stop = next(t for t in tasks if 'ansible.builtin.fail' in t)
    assert stop['when'] == 'blockers.rc == 1'
    assert tasks.index(check) < tasks.index(stop) < tasks.index(remove)


@pytest.fixture
def kubectl(tmp_path):
    """A stand-in kubectl: prints $POLICIES, or fails like an API that is down when it is unset."""
    path = tmp_path / 'kubectl'
    path.write_text('#!/bin/sh\n[ -n "$POLICIES" ] && exec cat "$POLICIES"\n'
                    'echo "The connection to the server was refused" >&2; exit 1\n')
    path.chmod(0o755)
    return path


def run_kubectl(kubectl, tmp_path, policies=None):
    env = dict(os.environ)
    env.pop('POLICIES', None)
    if policies is not None:
        (tmp_path / 'policies.json').write_text(json.dumps({'items': policies}))
        env['POLICIES'] = str(tmp_path / 'policies.json')
    return subprocess.run([sys.executable, '-I', str(SCRIPT), '--kubectl', str(kubectl)], capture_output=True,
                          text=True, check=False, env=env)


def test_kubectl_mode_reads_the_policies_itself(kubectl, tmp_path):
    out = run_kubectl(kubectl, tmp_path, [policy('gatekeeper-k8spsphostnamespace')])
    assert out.returncode == 1 and out.stdout.startswith('gatekeeper-k8spsphostnamespace:')
    assert run_kubectl(kubectl, tmp_path, [policy('harmless', param=None)]).returncode == 0


def test_kubectl_mode_without_an_api_is_status_3(kubectl, tmp_path):
    out = run_kubectl(kubectl, tmp_path)
    assert out.returncode == 3 and 'refused' in out.stderr
