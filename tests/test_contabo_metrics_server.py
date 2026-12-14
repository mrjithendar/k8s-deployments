"""create-contabo-k3s.yml's Infrastructure job and k3s's own metrics-server (KAN-137): Helm's earlier install left its
selector on Service kube-system/metrics-server, which then selected none of k3s's pods, so the Metrics API was down.
Where var.metrics_server is false, a plan reports a wrong selector and an apply sets it back to k8s-app=metrics-server.
The step runs against a stand-in terraform and kubectl."""
import json
import os
from pathlib import Path
import shutil
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())
JOB = WORKFLOW['jobs']['infrastructure']
NAME = "metrics-server Service selects k3s's pods"
HELM_SELECTOR = {'app.kubernetes.io/instance': 'metrics-server', 'app.kubernetes.io/name': 'metrics-server',
                 'k8s-app': 'metrics-server'}

pytestmark = pytest.mark.skipif(shutil.which('jq') is None, reason='jq is not installed')


def step(name):
    return next(i for i, s in enumerate(JOB['steps']) if s.get('name', '') == name)


def test_runs_on_plans_too_after_the_state_entry_is_forgotten_and_before_the_plan():
    s = JOB['steps'][step(NAME)]
    assert 'if' not in s and s['env']['ACTION'] == '${{ inputs.action }}'
    assert step("Forget Helm's metrics-server where k3s runs its own") < step(NAME) < step('terraform plan')


def run(tmp_path, action, selector, metrics_server='false', service=True):
    calls = tmp_path / 'calls'
    (tmp_path / 'terraform').write_text(f'#!/bin/sh\ncat >/dev/null\necho {metrics_server}\n')
    svc = json.dumps({'spec': {'selector': selector}})
    (tmp_path / 'kubectl').write_text(
        '#!/bin/sh\n'
        f'echo "$*" >> "{calls}"\n'
        'case "$*" in\n'
        f"  *' get service metrics-server -o json') {'' if service else 'exit 1;'} echo '{svc}';;\n"
        'esac\n')
    for tool in ('terraform', 'kubectl'):
        (tmp_path / tool).chmod(0o755)
    env = {**os.environ, 'PATH': f'{tmp_path}:{os.environ["PATH"]}', 'ACTION': action, 'INFRA': 'x',
           'INFRA_VARS': 'y'}
    out = subprocess.run(['bash', '-c', JOB['steps'][step(NAME)]['run']], env=env, capture_output=True, text=True,
                         check=False)
    return out, (calls.read_text().splitlines() if calls.exists() else [])


def test_an_apply_replaces_helms_selector_and_waits_for_the_metrics_api(tmp_path):
    out, calls = run(tmp_path, 'apply', HELM_SELECTOR)
    assert out.returncode == 0, out.stderr
    patch = next(c for c in calls if ' patch service metrics-server ' in c)
    ops = json.loads(patch.split(' -p ', 1)[1])
    assert ops == [{'op': 'replace', 'path': '/spec/selector', 'value': {'k8s-app': 'metrics-server'}}]
    assert any('apiservice/v1beta1.metrics.k8s.io' in c for c in calls)


def test_a_plan_only_warns(tmp_path):
    out, calls = run(tmp_path, 'plan', HELM_SELECTOR)
    assert out.returncode == 0 and '::warning::' in out.stdout
    assert not any(' patch ' in c or ' wait ' in c for c in calls)


def test_the_right_selector_is_left_alone(tmp_path):
    out, calls = run(tmp_path, 'apply', {'k8s-app': 'metrics-server'})
    assert out.returncode == 0, out.stderr
    assert not any(' patch ' in c for c in calls)


def test_nothing_happens_where_the_stack_installs_metrics_server(tmp_path):
    out, calls = run(tmp_path, 'apply', HELM_SELECTOR, metrics_server='true')
    assert out.returncode == 0 and calls == []


def test_a_missing_service_is_a_warning(tmp_path):
    out, calls = run(tmp_path, 'apply', {}, service=False)
    assert out.returncode == 0 and '::warning::' in out.stdout
    assert not any(' patch ' in c for c in calls)
