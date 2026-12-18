"""The workflows share one way to the cluster's API, one log-masking list and one queue for manual cluster runs.

docs/workflows.md says what each workflow does. This repository is public, so its run logs are too: every workflow
that reaches the cluster masks addresses and ids with the same sed program (env REDACT), and opens the API only
through .github/actions/contabo-k3s-kubeconfig, which masks what it prints.
"""
import pathlib
import subprocess

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = {p.name: yaml.safe_load(p.read_text()) for p in sorted((ROOT / '.github/workflows').glob('*.yml'))}
KUBECONFIG_ACTION = './.github/actions/contabo-k3s-kubeconfig'
ACTION = yaml.safe_load((ROOT / '.github/actions/contabo-k3s-kubeconfig/action.yml').read_text())
SHARED_QUEUE = {'create-contabo-k3s.yml', 'contabo-worker-desktop.yml', 'contabo-k3s-ci-access.yml', 'lab-secrets.yml',
                'update-ip-allow-list.yml', 'rotate-ssh-key.yml'}


def jobs():
    for name, workflow in WORKFLOWS.items():
        for job_name, job in workflow['jobs'].items():
            yield name, workflow, job_name, job


def redact(workflow, job):
    return (job.get('env') or {}).get('REDACT') or (workflow.get('env') or {}).get('REDACT')


def test_every_workflow_masks_with_the_same_list():
    values = {}
    for name, workflow, job_name, job in jobs():
        uses = any('REDACT' in s.get('run', '') or s.get('uses') == KUBECONFIG_ACTION for s in job.get('steps', []))
        if uses:
            assert redact(workflow, job), f'{name} {job_name} uses REDACT without setting it'
            values[f'{name} {job_name}'] = redact(workflow, job)
    assert len(values) >= 7
    assert len(set(values.values())) == 1, values


def test_the_list_masks_addresses_and_ids():
    program = next(iter({redact(w, j) for _, w, _, j in jobs() if redact(w, j)}))
    sample = '\n'.join([
        'ok: [203.0.113.7] and 2a02:c207:2000:1234::1',
        'vmi123456.contaboserver.net vmi654321',
        'contabo_instance.node[id=203.0.113.7]',
        'instance 2026123456',
        'zone 0123456789abcdef0123456789abcdef',
        'ocid1.instance.oc1.ap-hyderabad-1.anuhsljrexampleexampleexampleexample',
    ])
    out = subprocess.run(['sed', '-E', program], input=sample, capture_output=True, text=True, check=True).stdout
    for secret in ('203.0.113.7', '2a02:c207', 'vmi123456', 'contaboserver', '2026123456', '0123456789abcdef',
                   'anuhsljr'):
        assert secret not in out, out
    assert out.count('x.x.x.x') == 1 and '[id=hidden]' in out and 'ocid-hidden' in out


def test_no_workflow_opens_the_api_tunnel_on_its_own():
    for name, _, job_name, job in jobs():
        for step in job.get('steps', []):
            run = step.get('run', '')
            assert not ('download-kubeconfig.sh' in run and '--tunnel' in run), f'{name} {job_name}: {step.get("name")}'


def test_the_shared_step_comes_after_the_ssh_key():
    users = 0
    for name, _, job_name, job in jobs():
        steps = job.get('steps', [])
        for i, step in enumerate(steps):
            if step.get('uses') != KUBECONFIG_ACTION:
                continue
            users += 1
            before = steps[:i]
            assert any(s.get('uses') == './.github/actions/contabo-k3s-setup' or '~/.ssh/k3s' in s.get('run', '')
                       for s in before), f'{name} {job_name}'
    assert users == 8


def test_the_shared_step_masks_before_it_prints():
    run = ACTION['runs']['steps'][0]['run']
    assert '[[ -n "${REDACT:-}" ]] ||' in run
    assert run.index('echo "::add-mask::$master"') < run.index('download-kubeconfig.sh')
    assert '--tunnel 6443 "$master" 2>&1 \\\n  | sed -u -E "$REDACT"' in run
    assert 'KUBECONFIG=%s\\nMASTER=%s\\n' in run
    assert ACTION['runs']['steps'][0]['env'] == {'KUBECONFIG_PATH': '${{ inputs.kubeconfig }}'}


def test_manual_cluster_runs_share_one_queue_and_schedules_have_their_own():
    for name, workflow in WORKFLOWS.items():
        group = workflow.get('concurrency', {}).get('group')
        if name in SHARED_QUEUE:
            assert workflow['concurrency'] == {'group': 'terraform-contabo-k3s', 'cancel-in-progress': False}, name
            assert 'schedule' not in workflow[True], name
        else:
            assert group != 'terraform-contabo-k3s', name


def test_every_workflow_is_listed_in_the_docs():
    docs = (ROOT / 'docs/workflows.md').read_text()
    for name, workflow in WORKFLOWS.items():
        assert f'`{name}`' in docs, name
        assert f'| {workflow["name"]} |' in docs, name
