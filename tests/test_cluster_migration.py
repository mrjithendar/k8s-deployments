"""cluster-migration/ and the workflow "Migrate cluster" (migrate-cluster.yml). No cluster needed."""
from pathlib import Path
import os
import re
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
DIR = ROOT / 'cluster-migration'
SCRIPTS = ['migrate.sh', 'connect.sh', 'lib.sh', 'backup.sh', 'restore.sh']
WORKFLOW = yaml.safe_load((ROOT / '.github/workflows/migrate-cluster.yml').read_text())
JOB = WORKFLOW['jobs']['migrate']
STOP_KINDS = {'application', 'cronjob', 'scaledobject', 'deployment', 'statefulset'}


def conf(name):
    """An array (or variable) of migrate.conf, as bash reads it."""
    out = subprocess.run(['bash', '-c', f'. "$1"; printf "%s\\n" "${{{name}[@]}}"', 'sh', str(DIR / 'migrate.conf')],
                         capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


@pytest.mark.parametrize('script', SCRIPTS)
def test_scripts_parse(script):
    subprocess.run(['bash', '-n', str(DIR / script)], check=True)


@pytest.mark.parametrize('script', ['migrate.sh', 'backup.sh', 'restore.sh'])
def test_help_from_another_directory(script):
    result = subprocess.run(['bash', str(DIR / script), '--help'], cwd='/tmp', capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip()


def test_every_workflow_step_is_a_step_of_the_script():
    help_text = subprocess.run(['bash', str(DIR / 'migrate.sh'), '--help'], capture_output=True, text=True).stdout
    script_steps = set(re.findall(r'^  \./migrate\.sh (\w+)', help_text, re.M))
    options = WORKFLOW[True]['workflow_dispatch']['inputs']['step']['options']
    assert {o.split()[0] for o in options} == script_steps
    assert WORKFLOW[True]['workflow_dispatch']['inputs']['step']['default'] == 'check'   # the read-only one


def test_conf_lists_are_well_formed():
    assert conf('FROM') and conf('TO') and conf('FROM') != conf('TO')
    for s in conf('SECRETS') + conf('VOLUMES'):
        assert re.fullmatch(r'[a-z0-9-]+/[a-z0-9.-]+', s), s
    for item in conf('STOP'):
        ns, kind, name = item.split('/')
        assert kind in STOP_KINDS and ns and name, item
    for db in conf('DATABASES'):
        assert re.fullmatch(r'[a-z0-9_]+', db), db


def test_runs_from_master_through_its_environment_one_at_a_time():
    assert WORKFLOW[True].keys() == {'workflow_dispatch'}
    assert JOB['environment'] == 'cluster-migration' and JOB['if'] == "github.ref == 'refs/heads/master'"
    assert WORKFLOW['permissions'] == {'contents': 'read'}
    assert WORKFLOW['concurrency']['cancel-in-progress'] is False


def test_inputs_and_secrets_reach_the_shell_only_through_env():
    for s in JOB['steps']:
        assert '${{' not in s.get('run', ''), s.get('name')


def test_output_is_redacted_and_credentials_removed_whatever_happened():
    run = next(s['run'] for s in JOB['steps'] if 'migrate.sh' in s.get('run', ''))
    assert '| sed -u -E "$REDACT"' in run and 'set -euo pipefail' in run
    last = JOB['steps'][-1]
    assert last['if'] == 'always()'
    for path in ('"$RUNNER_TEMP"/kubeconfig*', '"$RUNNER_TEMP/backups"', '"$RUNNER_TEMP/data"'):
        assert path in last['run']


def test_connect_says_what_is_missing():
    env = {k: v for k, v in os.environ.items() if not k.startswith(('FROM_', 'TO_', 'SSH_'))}
    result = subprocess.run(['bash', str(DIR / 'connect.sh'), '/tmp/never-written'], capture_output=True, text=True, env=env)
    assert result.returncode == 1
    assert 'FROM_KUBECONFIG is not set' in result.stderr
