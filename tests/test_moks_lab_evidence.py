"""KAN-252 (moks-cms D-452): the desktop's moks-lab-evidence script, which sends one Lab run to a draft's revision."""
import importlib.machinery
import importlib.util
import json
import os
import stat
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / 'deploy/minikube/ubuntu-desktop/image/moks-lab-evidence'
loader = importlib.machinery.SourceFileLoader('moks_lab_evidence', str(SCRIPT))
spec = importlib.util.spec_from_loader('moks_lab_evidence', loader)
mle = importlib.util.module_from_spec(spec)
# No bytecode next to the script: the image tag is a hash of every file in image/ (test_ubuntu_desktop).
_write, sys.dont_write_bytecode = sys.dont_write_bytecode, True
try:
    loader.exec_module(mle)
finally:
    sys.dont_write_bytecode = _write

DRAFT = '7c9e6679-7425-40de-944b-e07fc1f90ae7'
REVISION = 'sha256:' + 'a' * 64
PNG = b'\x89PNG\r\n\x1a\n' + b'\0' * 32


@pytest.fixture
def key(tmp_path, monkeypatch):
    path = tmp_path / 'evidence-key'
    path.write_text('jk_test_key\n')
    path.chmod(0o600)
    monkeypatch.setattr(mle, 'KEY_FILE', path)
    monkeypatch.setattr(mle.read_key, '__defaults__', (path,))
    return path


@pytest.fixture
def cms(monkeypatch):
    calls = []
    state = {'ticket': {'draftId': DRAFT, 'articleId': 'p1', 'title': 't', 'status': 'ready_for_review', 'open': True, 'revision': REVISION},
             'answer': (201, {'data': {'ok': True, 'evidenceId': 'e1', 'replay': False, 'revision': REVISION, 'media': []}})}

    def call(method, path, key, body=None):
        calls.append((method, path, key, body))
        if method == 'GET':
            return 200, {'data': state['ticket']}
        return state['answer']

    monkeypatch.setattr(mle, 'call', call)
    return calls, state


def test_image_installs_the_script_and_it_is_executable():
    dockerfile = (SCRIPT.parent / 'Dockerfile').read_text()
    assert 'COPY desktop-start desktop-remote-control moks-lab-evidence /usr/local/bin/' in dockerfile
    assert os.stat(SCRIPT).st_mode & stat.S_IXUSR


def test_the_key_comes_only_from_a_private_file(tmp_path):
    path = tmp_path / 'k'
    with pytest.raises(mle.Refused, match='No key'):
        mle.read_key(path)
    path.write_text('jk_x')
    path.chmod(0o644)
    with pytest.raises(mle.Refused, match='chmod 600'):
        mle.read_key(path)
    path.chmod(0o600)
    assert mle.read_key(path) == 'jk_x'
    path.write_text('not a key')
    with pytest.raises(mle.Refused):
        mle.read_key(path)
    source = SCRIPT.read_text()
    assert 'os.environ.get("MOKS_LAB_EVIDENCE_KEY' not in source and '--key' not in source


def test_the_site_must_be_https(monkeypatch):
    monkeypatch.setenv('MOKS_LAB_CMS', 'http://jithendar.com')
    with pytest.raises(mle.Refused):
        mle.site()
    monkeypatch.setenv('MOKS_LAB_CMS', 'https://jithendar.com/')
    assert mle.site() == 'https://jithendar.com'


def test_submits_the_run_for_the_revision_the_draft_has_now(key, cms, tmp_path):
    calls, _ = cms
    capture = tmp_path / 'terminal.png'
    capture.write_bytes(PNG)
    assert mle.main(['submit', DRAFT, '--title', 'Print 42', '--command', "python3 -c 'print(42)'", '--command', 'exit 3', '--capture', str(capture), '--checked']) == 0
    (get, post) = calls
    assert get[:2] == ('GET', f'/api/v1/lab/evidence/drafts/{DRAFT}') and get[2] == 'jk_test_key'
    body = post[3]
    assert post[1] == '/api/v1/lab/evidence'
    assert body['draftId'] == DRAFT and body['revision'] == REVISION
    assert body['items'][0] == {'command': "python3 -c 'print(42)'", 'output': '42\n', 'exitCode': 0, 'timedOut': False}
    assert body['items'][1]['exitCode'] == 3
    assert body['media'][0]['mimeType'] == 'image/png' and body['media'][0]['checked'] is True
    assert len(body['run']['id']) == 36


def test_refuses_a_closed_draft_and_unchecked_or_whole_desktop_captures(key, cms, tmp_path, capsys):
    calls, state = cms
    state['ticket'] = {**state['ticket'], 'open': False, 'status': 'published'}
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'true']) == 2
    assert 'published' in capsys.readouterr().err
    state['ticket'] = {**state['ticket'], 'open': True}
    shot = tmp_path / 'Screenshot From 2026-12-18 13-20-11.png'
    shot.write_bytes(PNG)
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'true', '--capture', str(shot), '--checked']) == 2
    plain = tmp_path / 'terminal.png'
    plain.write_bytes(PNG)
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'true', '--capture', str(plain)]) == 2
    jpeg = tmp_path / 'terminal.jpg'
    jpeg.write_bytes(b'x')
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'true', '--capture', str(jpeg), '--checked']) == 2
    assert all(c[0] == 'GET' for c in calls)


def test_dry_run_sends_nothing_and_a_refusal_shows_the_reason(key, cms, capsys):
    calls, state = cms
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'echo hi', '--dry-run']) == 0
    assert all(c[0] == 'GET' for c in calls)
    out = capsys.readouterr().out
    assert json.loads(out[out.index('\n{') + 1:])['revision'] == REVISION
    state['answer'] = (422, {'error': {'message': 'Refused: revision changed.', 'issues': ['revision changed']}})
    assert mle.main(['submit', DRAFT, '--title', 'x x x', '--command', 'true']) == 2
    assert 'revision changed' in capsys.readouterr().err


def test_commands_run_in_an_empty_folder_with_a_time_limit(monkeypatch):
    monkeypatch.setattr(mle, 'COMMAND_TIMEOUT', 1)
    items = mle.run_commands(['ls -A | wc -l', 'sleep 5'])
    assert items[0]['output'].strip() == '0'
    assert items[1]['timedOut'] is True and items[1]['exitCode'] is None
