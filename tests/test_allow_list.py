"""contabo-k3s/allow-list.py: the ADMIN_CIDRS and RDP secrets, as a JSON list or comma separated."""
import json
import subprocess
import sys
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'contabo-k3s/allow-list.py'


def run(*args):
    return subprocess.run([sys.executable, '-I', str(SCRIPT), *args], capture_output=True, text=True)


def admin(text):
    result = run('admin', text)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def test_json_and_comma_forms_give_the_same_list():
    want = ['8.8.8.8/32', '1.1.1.0/24']
    assert admin('["8.8.8.8/32", "1.1.1.0/24"]') == want
    assert admin('8.8.8.8/32,1.1.1.0/24') == want
    assert admin(' 8.8.8.8 , 1.1.1.0/24\n') == want
    assert admin('8.8.8.8\n1.1.1.0/24') == want
    assert admin('') == []
    assert run('admin', '--csv', '["8.8.8.8", "1.1.1.0/24"]').stdout.strip() == '8.8.8.8/32,1.1.1.0/24'


def test_a_bad_entry_fails_without_printing_it():
    for bad in ['8.8.8.8;9.9.9.9', '["8.8.8.8"', '1.1.1.7/24', 'not-an-address', '[1]']:
        result = run('admin', bad)
        assert result.returncode == 1, bad
        assert '::error::ADMIN_CIDRS' in result.stderr
        assert '8.8.8.8' not in result.stderr and '1.1.1.7' not in result.stderr


def test_rdp_takes_the_secret_else_the_ipv4_entries_of_admin():
    listed = json.dumps(['8.8.8.8/32', '10.0.0.0/8', '2001:4860::/32'])
    assert json.loads(run('rdp', '', listed).stdout) == ['8.8.8.8/32']
    assert json.loads(run('rdp', '9.9.9.9', listed).stdout) == ['9.9.9.9/32']


def test_rdp_refuses_example_addresses():
    result = run('rdp', '["203.0.113.4", "198.51.100.7"]', '[]')
    assert result.returncode == 1 and 'example address' in result.stderr
