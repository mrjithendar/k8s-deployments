"""create-contabo-k3s.yml's Infrastructure job and the Istio mesh: namespace monitoring is in the mesh before Helm starts
Prometheus there (it scrapes the STRICT namespaces through its own sidecar), and contabo-k3s/mesh-sidecars.sh restarts
the workloads whose pods started before their namespace joined the mesh. The script runs against a stand-in kubectl."""
import json
import os
from pathlib import Path
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())
JOB = WORKFLOW['jobs']['infrastructure']
SCRIPT = ROOT / 'contabo-k3s/mesh-sidecars.sh'


def step(name):
    """Index of the Infrastructure job's step whose name starts with `name`."""
    return next(i for i, s in enumerate(JOB['steps']) if s.get('name', '').startswith(name))


# The workflow.

def test_monitoring_joins_the_mesh_before_helm_starts_prometheus():
    namespace = yaml.safe_load((ROOT / 'deploy/minikube/namespaces/monitoring.yaml').read_text())
    assert namespace['metadata']['labels']['istio-injection'] == 'enabled'
    run = JOB['steps'][step('Prerequisites on the cluster')]['run']
    assert 'kubectl apply -f deploy/minikube/namespaces/monitoring.yaml' in run
    assert step('Prerequisites on the cluster') < step('terraform plan')


def test_sidecars_are_checked_on_a_plan_and_restored_on_an_apply_before_the_verify():
    mesh = JOB['steps'][step('Mesh sidecars')]
    assert 'if' not in mesh   # a plan lists them too
    assert mesh['env']['ACTION'] == '${{ inputs.action }}'
    assert 'bash contabo-k3s/mesh-sidecars.sh --check' in mesh['run'] and '"$ACTION" == apply' in mesh['run']
    assert step('terraform apply') < step('Mesh sidecars') < step('Verify')


# The script.

def pod(name, owner=None, containers=('app',), init=(), **extra):
    spec = {'containers': [{'name': c} for c in containers], 'initContainers': [{'name': c} for c in init]}
    spec.update(extra.pop('spec', {}))
    meta = {'name': name, **extra.pop('metadata', {})}
    if owner:
        meta['ownerReferences'] = [{'kind': owner[0], 'name': owner[1], 'controller': True}]
    return {'metadata': meta, 'spec': spec, 'status': {'phase': extra.pop('phase', 'Running')}}


def cluster(**overrides):
    rs = lambda name: ('ReplicaSet', name)   # noqa: E731
    monitoring = [
        pod('prometheus-7d-a', rs('prometheus-7d')),
        pod('grafana-59-a', rs('grafana-59'), containers=('grafana', 'grafana-sc-dashboard')),
        pod('loki-0', ('StatefulSet', 'loki')),
        # Two pods of one Deployment: one restart.
        pod('alloy-68-a', rs('alloy-68')),
        pod('alloy-68-b', rs('alloy-68'), phase='Pending'),
        # Not counted.
        pod('meshed-1', rs('meshed-1'), init=('istio-init', 'istio-proxy')),
        pod('meshed-2', rs('meshed-2'), containers=('app', 'istio-proxy')),
        pod('opted-out', rs('opted-out-1'), metadata={'annotations': {'sidecar.istio.io/inject': 'false'}}),
        pod('opted-out-label', rs('opted-out-2'), metadata={'labels': {'sidecar.istio.io/inject': 'false'}}),
        pod('node-agent-a', ('DaemonSet', 'node-agent'), spec={'hostNetwork': True}),
        pod('backup-123', ('Job', 'backup-123')),
        pod('going-away', rs('prometheus-old'), metadata={'deletionTimestamp': '2026-12-01T00:00:00Z'}),
        pod('finished', rs('prometheus-old'), phase='Succeeded'),
        # An operator's pod: listed, not restarted.
        pod('postgres-cluster-1', ('Cluster', 'postgres-cluster')),
    ]
    state = {
        'labelled': ['monitoring'],
        'pods': {'monitoring': monitoring,
                 # Not in the mesh: never looked at.
                 'kube-system': [pod('coredns-1', rs('coredns-1'))]},
        'replicasets': {f'monitoring/{n}': ['Deployment', n.rsplit('-', 1)[0]]
                        for n in ('prometheus-7d', 'grafana-59', 'alloy-68', 'meshed-1', 'meshed-2', 'opted-out-1',
                                  'opted-out-2', 'prometheus-old')},
    }
    state.update(overrides)
    return state


FAKE_KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ['FAKE_DIR']
args = [a for a in sys.argv[1:] if not a.startswith('--request-timeout')]
with open(f'{d}/kubectl.log', 'a') as log:
    log.write(' '.join(args) + '\n')
state = json.load(open(f'{d}/state.json'))
ns = None
if args[:1] == ['-n']:
    ns, args = args[1], args[2:]

def owner(p):
    o = next((r for r in p['metadata'].get('ownerReferences', []) if r.get('controller')), None)
    if o and o['kind'] == 'ReplicaSet':
        return tuple(state['replicasets'][f"{ns}/{o['name']}"])
    return (o['kind'], o['name']) if o else None

if args[:2] == ['get', 'namespaces']:
    print(' '.join(state['labelled']))
elif args[:2] == ['get', 'pods']:
    print(json.dumps({'items': state['pods'].get(ns, [])}))
elif args[:2] == ['get', 'replicaset']:
    print(' '.join(state['replicasets'][f'{ns}/{args[2]}']))
elif args[:2] == ['rollout', 'restart']:
    kind, name = args[2].split('/')
    if not os.environ.get('FAKE_NO_INJECT'):
        for p in state['pods'][ns]:
            if owner(p) and owner(p)[0].lower() == kind and owner(p)[1] == name:
                p['spec']['containers'].append({'name': 'istio-proxy'})
    json.dump(state, open(f'{d}/state.json', 'w'))
    print(f'{args[2]} restarted')
elif args[:2] == ['rollout', 'status']:
    print(f'{args[2]} rolled out')
else:
    sys.exit(f'fake kubectl: unexpected {args}')
'''


@pytest.fixture
def fakes(tmp_path):
    (tmp_path / 'bin').mkdir()
    (tmp_path / 'bin' / 'kubectl').write_text(FAKE_KUBECTL)
    (tmp_path / 'bin' / 'kubectl').chmod(0o755)
    return tmp_path


def run(fakes, state, *args, **env):
    (fakes / 'state.json').write_text(json.dumps(state))
    summary = fakes / 'summary'
    result = subprocess.run(
        ['bash', str(SCRIPT), *args], capture_output=True, text=True,
        env={'PATH': f'{fakes / "bin"}:{os.environ["PATH"]}', 'HOME': str(fakes), 'FAKE_DIR': str(fakes),
             'GITHUB_STEP_SUMMARY': str(summary), **env})
    log = (fakes / 'kubectl.log').read_text() if (fakes / 'kubectl.log').exists() else ''
    # "<namespace> <kind>/<name>" per rollout restart.
    restarts = sorted(line.replace('-n ', '', 1).replace(' rollout restart ', ' ') for line in log.splitlines()
                      if ' rollout restart ' in line)
    return result, restarts, summary.read_text() if summary.exists() else ''


WANT = ['deployment/alloy', 'deployment/grafana', 'deployment/prometheus', 'statefulset/loki']


def test_a_plan_lists_them_and_restarts_nothing(fakes):
    result, restarts, summary = run(fakes, cluster(), '--check')
    assert result.returncode == 0, result.stderr
    assert restarts == []
    for workload in WANT:
        assert f'monitoring {workload}' in result.stdout and f'monitoring {workload}' in summary
    assert '::warning::4 workload(s) started without their Istio sidecar' in result.stdout


def test_an_apply_restarts_each_workload_once_and_checks_the_new_pods(fakes):
    result, restarts, summary = run(fakes, cluster())
    assert result.returncode == 0, result.stdout + result.stderr
    assert restarts == ['monitoring ' + w for w in WANT]
    log = (fakes / 'kubectl.log').read_text()
    assert all(f'-n monitoring rollout status {w} --timeout=10m' in log for w in WANT)
    assert '4 workload(s) restarted with their sidecar' in result.stdout


def test_skipped_pods_never_reach_a_restart(fakes):
    result, restarts, _ = run(fakes, cluster())
    names = ' '.join(restarts)
    for skipped in ('meshed', 'opted-out', 'node-agent', 'backup', 'coredns', 'prometheus-old'):
        assert skipped not in names
    assert 'kube-system' not in (fakes / 'kubectl.log').read_text()


def test_an_operator_s_pod_is_named_for_a_hand_restart(fakes):
    result, restarts, summary = run(fakes, cluster())
    assert '::warning::no sidecar: monitoring/postgres-cluster-1 (owner Cluster postgres-cluster' in result.stdout
    assert 'postgres-cluster' not in ' '.join(restarts)
    assert 'monitoring/postgres-cluster-1' in summary


def test_no_sidecar_after_the_restart_fails_the_job(fakes):
    result, restarts, _ = run(fakes, cluster(), FAKE_NO_INJECT='1')
    assert result.returncode == 1
    assert restarts == ['monitoring ' + w for w in WANT]
    assert "::error::Restarted, still without an Istio sidecar" in result.stdout
    assert 'monitoring/prometheus-7d-a' in result.stdout


def test_a_meshed_cluster_is_left_alone(fakes):
    state = cluster(pods={'monitoring': [pod('prometheus-7d-a', ('ReplicaSet', 'prometheus-7d'), init=('istio-proxy',))]})
    result, restarts, summary = run(fakes, state)
    assert result.returncode == 0 and restarts == []
    assert 'Every pod in a mesh namespace has its Istio sidecar.' in summary


def test_unknown_arguments_are_refused(fakes):
    result, _, _ = run(fakes, cluster(), '--force')
    assert result.returncode == 2 and 'usage' in result.stderr
