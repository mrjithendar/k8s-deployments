"""Create Contabo k3s, 2026-12-17: the infrastructure job stopped on Terraform's "Each entry must be a CIDR" because
secret ADMIN_CIDRS held an entry without a prefix, which the cluster side accepts. contabo-k3s/admin-cidrs.py now reads
the secret as a person writes it, gives a bare address its single-host prefix, and stops the run before Terraform,
naming the entry's position (never its value) when one is not an address."""
import json
import os
from pathlib import Path
import subprocess
import sys

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'contabo-k3s/admin-cidrs.py'
WORKFLOW = ROOT / '.github/workflows/create-contabo-k3s.yml'


def run(value):
    env = {k: v for k, v in os.environ.items() if k != 'ADMIN_CIDRS'}
    env['ADMIN_CIDRS'] = value
    return subprocess.run([sys.executable, '-I', str(SCRIPT)], env=env, capture_output=True, text=True, check=False)


@pytest.mark.parametrize('value, expected', [
    ('203.0.113.4/32', ['203.0.113.4/32']),
    ('203.0.113.4', ['203.0.113.4/32']),
    ('2001:db8::1', ['2001:db8::1/128']),
    (' 203.0.113.4 , 198.51.100.0/24 ', ['203.0.113.4/32', '198.51.100.0/24']),
    ('203.0.113.4\n198.51.100.7', ['203.0.113.4/32', '198.51.100.7/32']),
    ('["203.0.113.4/32", "198.51.100.7"]', ['203.0.113.4/32', '198.51.100.7/32']),
    ('203.0.113.4/24', ['203.0.113.4/24']),
    ('203.0.113.4,,', ['203.0.113.4/32']),
])
def test_usable_entries_become_cidrs(value, expected):
    result = run(value)
    assert result.returncode == 0, result.stdout
    assert json.loads(result.stdout) == expected


@pytest.mark.parametrize('value, position, words', [
    ('myhome.example.com', 'entry 1 of 1', 'letters'),
    ('198.51.100.9/32, 198.51.100.400', 'entry 2 of 2', 'not an IPv4 or IPv6 address'),
    ('203.0.113.4/33', 'entry 1 of 1', 'prefix'),
    ('nothere/32', 'entry 1 of 1', 'before /'),
])
def test_unusable_entry_stops_with_its_position_and_not_its_value(value, position, words):
    result = run(value)
    assert result.returncode == 1
    assert result.stdout.startswith('::error::')
    assert position in result.stdout and words in result.stdout
    for part in value.replace(',', ' ').split():
        assert part not in result.stdout


@pytest.mark.parametrize('value', ['', ' , ', '[]'])
def test_empty_list_stops(value):
    result = run(value)
    assert result.returncode == 1
    assert 'no entries' in result.stdout


def test_infrastructure_job_uses_the_script_and_masks_each_entry():
    jobs = yaml.safe_load(WORKFLOW.read_text())['jobs']
    steps = [s for job in jobs.values() for s in job.get('steps', []) if s.get('name') == 'Check settings'
             and 'TF_VAR_postgres_allowed_ips' in s.get('run', '')]
    assert len(steps) == 1
    script = steps[0]['run']
    assert 'contabo-k3s/admin-cidrs.py' in script
    assert script.index('admin-cidrs.py') < script.index('TF_VAR_postgres_allowed_ips')
    assert '::add-mask::$entry' in script.split('TF_VAR_postgres_allowed_ips')[0]
    assert 'split(",")' not in script
