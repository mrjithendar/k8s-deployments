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


# contabo-k3s/ip-allow-list.json: the lists in the repository, ahead of the secrets.
FILE = SCRIPT.parent / 'ip-allow-list.json'
WORKFLOWS = Path(__file__).resolve().parents[1] / '.github/workflows'


def run_with_file(tmp_path, content, *args):
    """The script next to a file of our own, as it reads the one next to it in the repository."""
    script = tmp_path / 'allow-list.py'
    script.write_text(SCRIPT.read_text())
    if content is not None:
        (tmp_path / 'ip-allow-list.json').write_text(content)
    return subprocess.run([sys.executable, '-I', str(script), *args], capture_output=True, text=True)


def test_the_repository_file_has_both_lists():
    data = json.loads(FILE.read_text())
    assert set(data) == {'admin', 'rdp'}
    # "rdp" is a list, or "disabled", the explicit off switch (tests/test_rdp_access.py).
    assert isinstance(data['admin'], list) and (isinstance(data['rdp'], list) or data['rdp'] == 'disabled')
    assert run('file', 'admin', 'from-the-secret').returncode == 0
    assert run('rdp-access', '', '[]').returncode == 0


def test_a_list_with_entries_in_the_file_replaces_its_secret(tmp_path):
    content = json.dumps({'admin': ['8.8.8.8', '1.1.1.0/24'], 'rdp': []})
    result = run_with_file(tmp_path, content, 'file', 'admin', '9.9.9.9/32')
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == ['8.8.8.8/32', '1.1.1.0/24']
    assert 'ip-allow-list.json (2 entries)' in result.stderr


def test_an_empty_list_or_no_file_keeps_the_secret_as_it_is(tmp_path):
    content = json.dumps({'admin': ['8.8.8.8'], 'rdp': []})
    for args in (('file', 'rdp', '9.9.9.9, 1.1.1.1'), ('file', 'rdp', '')):
        result = run_with_file(tmp_path, content, *args)
        assert result.returncode == 0 and result.stdout.rstrip('\n') == args[2]
        assert 'secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS' in result.stderr
    (tmp_path / 'ip-allow-list.json').unlink()
    result = run_with_file(tmp_path, None, 'file', 'admin', '["9.9.9.9/32"]')
    assert result.returncode == 0 and result.stdout.strip() == '["9.9.9.9/32"]'


def test_a_bad_file_stops_the_run(tmp_path):
    for content in ('{"admin": ["8.8.8.8"', '["8.8.8.8"]', '{"admin": "8.8.8.8"}', '{"admin": ["1.1.1.7/24"]}',
                    '{"admin": ["not-an-address"]}', '{"rdp": ["203.0.113.4"]}', '{"admin": ["198.51.100.0/24"]}'):
        key = 'rdp' if '"rdp"' in content else 'admin'
        result = run_with_file(tmp_path, content, 'file', key, '9.9.9.9')
        assert result.returncode == 1, content
        assert '::error::' in result.stderr and '9.9.9.9' not in result.stdout


def test_every_step_that_reads_the_secrets_reads_the_file_first():
    for name in ('create-contabo-k3s.yml', 'update-ip-allow-list.yml'):
        text = (WORKFLOWS / name).read_text()
        for step in text.split('      - ')[1:]:
            if '${{ secrets.ADMIN_CIDRS }}' not in step:
                continue
            run_block = step.split('run: |', 1)[1]
            file_read = run_block.index('allow-list.py file admin "$ADMIN_CIDRS"')
            for use in ('allow-list.py admin', 'admin-cidrs.py', '[[ -n "$ADMIN_CIDRS" ]]', 'ADMIN_CIDRS; do'):
                if use in run_block:
                    assert run_block.index(use) > file_read, (name, use)
            if 'RDP_ALLOWED_CIDRS:' in step:
                # The RDP list in one step that reads the file first and says where the list came from.
                assert 'allow-list.py rdp-access "$RDP_ALLOWED_CIDRS"' in run_block, name
                assert 'allow-list.py file rdp' not in run_block, name


def test_a_change_to_the_file_on_master_starts_update_ip_allow_list():
    import yaml
    workflow = yaml.safe_load((WORKFLOWS / 'update-ip-allow-list.yml').read_text())
    on = workflow[True]
    assert set(on) == {'workflow_dispatch', 'push'}
    assert on['push'] == {'branches': ['master'], 'paths': ['contabo-k3s/ip-allow-list.json']}
    assert workflow['jobs']['update']['if'] == "github.ref == 'refs/heads/master'"
