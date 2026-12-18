"""disk-cleanup.yml: disk-cleanup.sh --apply on the Contabo cluster every day at 06:00 IST and by hand, from master only.
mk4's job was removed (4310f7b): Contabo is the only cluster it cleans."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
import re

import yaml

ROOT = Path(__file__).resolve().parents[1]
TEXT = (ROOT / '.github/workflows/disk-cleanup.yml').read_text()
WORKFLOW = yaml.safe_load(TEXT)
JOB = WORKFLOW['jobs']['cleanup-contabo-k3s']
IST = timezone(timedelta(hours=5, minutes=30))


def start_utc():
    [entry] = WORKFLOW[True]['schedule']   # PyYAML reads the key "on" as True
    minute, hour, *rest = entry['cron'].split()
    assert rest == ['*', '*', '*'], 'every day'
    return datetime(2026, 1, 1, int(hour), int(minute), tzinfo=timezone.utc)


def step(text):
    """Index of the first step whose run script contains `text`."""
    return next(i for i, s in enumerate(JOB['steps']) if text in s.get('run', ''))


def test_runs_every_day_at_six_ist_and_by_hand():
    assert set(WORKFLOW[True]) == {'schedule', 'workflow_dispatch'}
    assert start_utc().astimezone(IST).strftime('%H:%M') == '06:00'
    assert set(WORKFLOW[True]['workflow_dispatch']['inputs']) == {'dry_run', 'only'}


def test_cleans_only_the_contabo_cluster():
    assert set(WORKFLOW['jobs']) == {'cleanup-contabo-k3s'}


def test_applies_from_master_through_environment_contabo_k3s_one_run_at_a_time():
    assert JOB['environment'] == 'contabo-k3s' and JOB['if'] == "github.ref == 'refs/heads/master'"
    assert WORKFLOW['permissions'] == {'contents': 'read', 'actions': 'read'}
    assert WORKFLOW['concurrency']['cancel-in-progress'] is False
    run = JOB['steps'][step('./disk-cleanup.sh')]['run']
    assert 'args=(--yes --only "$ONLY")' in run
    assert 'if [[ "$DRY_RUN" != true ]]; then args+=(--apply); fi' in run
    # A scheduled run has no inputs: it applies everything with the script's defaults.
    env = dict(JOB['env'])
    assert env.pop('REDACT')   # the log masking every workflow shares (tests/test_workflows.py)
    assert env == {'DRY_RUN': '${{ inputs.dry_run }}', 'ONLY': "${{ inputs.only || 'pods,nodes' }}"}


def test_inputs_and_secrets_reach_the_shell_only_through_env():
    for s in JOB['steps']:
        assert '${{' not in s.get('run', ''), s.get('name')
    assert not re.search(r'\$\{\{\s*secrets\.', yaml.safe_dump(JOB['env']))


def test_node_addresses_are_masked_before_the_script_prints_them():
    assert step('::add-mask::$ip') < step('./disk-cleanup.sh')


def test_credentials_and_the_tunnel_are_removed_whatever_happened():
    last = JOB['steps'][-1]
    assert last['if'] == 'always()'
    assert "pkill -f 'L 127.0.0.1:6443:'" in last['run']
    assert '"$RUNNER_TEMP/kubeconfig"' in last['run'] and '~/.ssh/k3s' in last['run']
    # The shared step writes the kubeconfig to $RUNNER_TEMP/kubeconfig (its default) and opens the tunnel.
    access = next(s for s in JOB['steps'] if s.get('uses') == './.github/actions/contabo-k3s-kubeconfig')
    assert 'with' not in access
    assert 'echo "SSH_KEY=$HOME/.ssh/k3s" >> "$GITHUB_ENV"' in JOB['steps'][step('$GITHUB_ENV')]['run']


def test_skips_while_a_cluster_change_runs_or_waits():
    # test_workflows.py's SHARED_QUEUE: the workflows of the terraform-contabo-k3s queue.
    shared = {'create-contabo-k3s.yml', 'contabo-worker-desktop.yml', 'contabo-k3s-ci-access.yml', 'lab-secrets.yml',
              'update-ip-allow-list.yml'}
    gate = JOB['steps'][0]
    assert gate['id'] == 'busy' and set(gate['env']['SHARED_QUEUE'].split()) == shared
    for status in ('in_progress', 'queued', 'waiting'):
        assert status in gate['run']
    assert "echo 'skip=true' >> \"$GITHUB_OUTPUT\"" in gate['run']
    # Nothing reaches the cluster after a skip; the summary and the clean-up of credentials still run.
    for s in JOB['steps'][1:]:
        if s.get('name') in ('Summary', 'Remove credentials and the tunnel'):
            assert s['if'] == 'always()'
        else:
            assert s['if'] == "steps.busy.outputs.skip != 'true'", s
