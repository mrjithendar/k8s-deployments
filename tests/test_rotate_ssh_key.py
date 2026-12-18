"""contabo-k3s/rotate-ssh-key.sh against fake nodes: an interrupted rotation resumes with its original key.

A fake `ssh` on PATH stands in for the nodes. Each node is a directory with root's and ubuntu's authorized_keys; a login
works when the key's public half is in that user's file, and the remote command runs locally with NODE_ROOT pointing at
the node's directory. A node with a file `down` refuses every connection; one with `fail-drop` fails every removal.
Every key here is generated for the test, and nothing reaches a real server.
"""

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'contabo-k3s' / 'rotate-ssh-key.sh'
NODES = {'master-1': '10.0.0.1', 'worker-1': '10.0.0.2', 'worker-2': '10.0.0.3'}

pytestmark = pytest.mark.skipif(shutil.which('ssh-keygen') is None, reason='needs ssh-keygen')

FAKE_SSH = r'''#!/usr/bin/env bash
key="" args=()
while (($#)); do
  case $1 in -i) key=$2; shift 2 ;; -o) shift 2 ;; -q) shift ;; *) args+=("$1"); shift ;; esac
done
target=${args[0]} user=${args[0]%@*} ip=${args[0]#*@}
cmd="${args[*]:1}"
dir="$FAKE_NODES/$ip"
[[ -d $dir && ! -e $dir/down ]] || exit 255
blob="$(ssh-keygen -y -P '' -f "$key" 2>/dev/null | awk '{print $2}')" || exit 255
case $user in root) f=$dir/root/.ssh/authorized_keys ;; ubuntu) f=$dir/home/ubuntu/.ssh/authorized_keys ;; *) exit 255 ;; esac
[[ -n $blob ]] && grep -qF -- "$blob" "$f" 2>/dev/null || exit 255
if [[ $cmd == "bash -s -- drop "* && -e $dir/fail-drop ]]; then cat >/dev/null; exit 1; fi
NODE_ROOT=$dir UBUNTU_HOME=/home/ubuntu exec bash -c "$cmd"
'''


def keygen(path, comment):
    subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', comment, '-f', str(path)], check=True)
    return path


def blob(key):
    return (Path(str(key) + '.pub') if not str(key).endswith('.pub') else Path(key)).read_text().split()[1]


def private_blob_of(path):
    """The public blob of a private key file, read from the key itself."""
    out = subprocess.run(['ssh-keygen', '-y', '-P', '', '-f', str(path)], check=True, capture_output=True, text=True)
    return out.stdout.split()[1]


class Cluster:
    def __init__(self, tmp):
        self.tmp = tmp
        bindir = tmp / 'bin'
        bindir.mkdir()
        (bindir / 'ssh').write_text(FAKE_SSH)
        (bindir / 'ssh').chmod(0o755)
        self.bin = bindir
        self.nodes_dir = tmp / 'nodes'
        self.original = keygen(tmp / 'original', 'original')
        self.unrelated = keygen(tmp / 'unrelated', 'someone-else')
        self.secret = tmp / 'secret'
        shutil.copy(self.original, self.secret)
        self.secret.chmod(0o600)
        self.state = tmp / 'state.json'
        for ip in NODES.values():
            for f in self.files(ip):
                f.parent.mkdir(parents=True)
                f.write_text((Path(str(self.original) + '.pub')).read_text())
                f.chmod(0o600)
        # Each user on master-1 also has a key that is not the cluster's: it must stay.
        for f in self.files(NODES['master-1']):
            f.write_text(f.read_text() + Path(str(self.unrelated) + '.pub').read_text())
        self.nodes_json = tmp / 'nodes.json'
        self.write_nodes(NODES)

    def write_nodes(self, nodes):
        self.nodes_json.write_text(json.dumps({n: {'ipv4': ip} for n, ip in nodes.items()}))

    def files(self, ip):
        return [self.nodes_dir / ip / 'root/.ssh/authorized_keys',
                self.nodes_dir / ip / 'home/ubuntu/.ssh/authorized_keys']

    def mark(self, node, name, on=True):
        p = self.nodes_dir / NODES[node] / name
        p.touch() if on else p.unlink(missing_ok=True)

    def run(self, mode, key=None, save='cat >"$SECRET"', check_save='true', **env):
        e = {**os.environ, 'PATH': f'{self.bin}:{os.environ["PATH"]}', 'FAKE_NODES': str(self.nodes_dir),
             'SECRET': str(self.secret), 'STATE_FILE': str(self.state), 'SSH_KEY': str(key or self.secret),
             'SAVE_KEY': save, 'CHECK_SAVE': check_save, 'GITHUB_ACTIONS': 'false', **env}
        p = subprocess.run(['bash', str(SCRIPT), mode, str(self.nodes_json)], env=e, capture_output=True, text=True)
        return p.returncode, p.stdout + p.stderr

    def state_json(self):
        return json.loads(self.state.read_text()) if self.state.exists() else None

    def holders(self, key_blob):
        return {(n, f.parts[-3]) for n, ip in NODES.items() for f in self.files(ip) if key_blob in f.read_text()}


@pytest.fixture
def cluster(tmp_path):
    return Cluster(tmp_path)


def all_users():
    return {(n, u) for n in NODES for u in ('root', 'ubuntu')}


def assert_no_private_material(cluster, *outputs):
    texts = list(outputs)
    if cluster.state.exists():
        texts.append(cluster.state.read_text())
    for text in texts:
        assert 'PRIVATE KEY' not in text
        for line in cluster.secret.read_text().splitlines()[1:-1]:
            assert line not in text


def test_clean_rotation_clears_the_state_and_keeps_other_keys(cluster):
    original = blob(cluster.original)
    code, out = cluster.run('rotate')
    assert code == 0, out
    new = private_blob_of(cluster.secret)
    assert new != original
    assert cluster.holders(original) == set()
    assert cluster.holders(new) == all_users()
    assert cluster.holders(blob(cluster.unrelated)) == {('master-1', 'root'), ('master-1', 'ubuntu')}
    assert cluster.state_json() is None
    assert 'rotation done' in out
    assert_no_private_material(cluster, out)


def test_failure_after_promotion_keeps_the_original_identity_and_resumes(cluster):
    original = blob(cluster.original)
    # The save goes through, then worker-2 refuses to give up the original key.
    code, out = cluster.run('rotate', save=f'cat >"$SECRET" && touch "$FAKE_NODES/{NODES["worker-2"]}/fail-drop"')
    assert code == 1, out
    new = private_blob_of(cluster.secret)
    state = cluster.state_json()
    assert state['original'].split()[1] == original
    assert state['replacement'].split()[1] == new
    assert state['nodes'] == {'master-1': 'revoked', 'worker-1': 'revoked', 'worker-2': 'pending'}
    assert cluster.holders(original) == {('worker-2', 'root'), ('worker-2', 'ubuntu')}
    assert cluster.holders(new) == all_users()
    assert 'worker-2 LOOK' in out
    assert_no_private_material(cluster, out)

    # A retry while worker-2 still fails changes nothing else and keeps the original key's identity.
    code, out = cluster.run('rotate')
    assert code == 1, out
    assert 'resuming the revocation' in out
    assert cluster.state_json() == state
    assert private_blob_of(cluster.secret) == new

    # A check refuses while the rotation is pending, and touches nothing.
    code, out = cluster.run('check')
    assert code == 1 and 'a rotation is pending' in out
    assert cluster.state_json() == state

    # Once worker-2 accepts the change, the retry finishes the original rotation and clears the state.
    cluster.mark('worker-2', 'fail-drop', on=False)
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert cluster.holders(original) == set()
    assert cluster.holders(new) == all_users()
    assert cluster.holders(blob(cluster.unrelated)) == {('master-1', 'root'), ('master-1', 'ubuntu')}
    assert cluster.state_json() is None
    assert 'worker-2 OK original key out' in out
    assert 'master-1 OK' not in out          # done nodes are not touched again
    assert_no_private_material(cluster, out)

    # With nothing pending, the next rotate is a new rotation of its own.
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert private_blob_of(cluster.secret) not in (original, new)
    assert cluster.holders(new) == set()


def test_unreachable_node_stays_pending_until_it_is_back(cluster):
    original = blob(cluster.original)
    code, out = cluster.run('rotate', save=f'cat >"$SECRET" && touch "$FAKE_NODES/{NODES["worker-1"]}/down"')
    assert code == 1, out
    assert cluster.state_json()['nodes']['worker-1'] == 'pending'
    cluster.mark('worker-1', 'down', on=False)
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert cluster.holders(original) == set()
    assert cluster.state_json() is None


def test_unconfirmed_save_that_went_through_is_finished_by_the_retry(cluster):
    original = blob(cluster.original)
    code, out = cluster.run('rotate', save='cat >"$SECRET"; exit 1')
    assert code == 1, out
    new = private_blob_of(cluster.secret)
    # Both keys still work everywhere, and the state is kept.
    assert cluster.holders(original) == all_users()
    assert cluster.holders(new) == all_users()
    assert set(cluster.state_json()['nodes'].values()) == {'pending'}
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert cluster.holders(original) == set()
    assert cluster.state_json() is None


def test_save_that_never_happened_is_undone_by_the_retry(cluster):
    original = blob(cluster.original)
    code, out = cluster.run('rotate', save='cat >/dev/null; exit 1')
    assert code == 1, out
    replacement = cluster.state_json()['replacement'].split()[1]
    assert cluster.holders(replacement) == all_users()
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert 'undone' in out
    assert cluster.holders(replacement) == set()
    assert cluster.holders(original) == all_users()
    assert cluster.state_json() is None


def test_a_key_that_is_neither_touches_nothing(cluster):
    cluster.run('rotate', save=f'cat >"$SECRET" && touch "$FAKE_NODES/{NODES["worker-2"]}/fail-drop"')
    state = cluster.state_json()
    stranger = keygen(cluster.tmp / 'stranger', 'stranger')
    before = {f: f.read_text() for ip in NODES.values() for f in cluster.files(ip)}
    code, out = cluster.run('rotate', key=stranger)
    assert code == 1 and 'neither key' in out
    assert cluster.state_json() == state
    assert {f: f.read_text() for f in before} == before


def test_a_node_gone_from_the_cluster_does_not_hold_up_the_rotation(cluster):
    cluster.run('rotate', save=f'cat >"$SECRET" && touch "$FAKE_NODES/{NODES["worker-2"]}/fail-drop"')
    cluster.write_nodes({n: ip for n, ip in NODES.items() if n != 'worker-2'})
    code, out = cluster.run('rotate')
    assert code == 0, out
    assert 'worker-2 LOOK no longer in the cluster' in out
    assert cluster.state_json() is None


def test_failed_state_write_changes_nothing(cluster):
    original = blob(cluster.original)
    code, out = cluster.run('rotate', STATE_FILE=str(cluster.tmp / 'missing-dir' / 'state.json'))
    assert code == 1, out
    assert 'could not write the rotation state' in out
    assert private_blob_of(cluster.secret) == original
    assert cluster.holders(original) == all_users()
    for ip in NODES.values():
        for f in cluster.files(ip):
            assert len([l for l in f.read_text().splitlines() if l.strip()]) in (1, 2)


def test_unreadable_state_touches_nothing(cluster):
    cluster.state.write_text('not json')
    code, out = cluster.run('rotate')
    assert code == 1 and 'cannot be read' in out
    code, out = cluster.run('rotate', STATE_GET='exit 1', STATE_SET='true', STATE_CLEAR='true')
    assert code == 1 and 'could not read the rotation state' in out


def test_check_changes_nothing(cluster):
    before = {f: f.read_text() for ip in NODES.values() for f in cluster.files(ip)}
    code, out = cluster.run('check')
    assert code == 0, out
    assert {f: f.read_text() for f in before} == before
    assert cluster.state_json() is None


def test_workflow_keeps_the_state_in_an_environment_variable():
    wf = (ROOT / '.github' / 'workflows' / 'rotate-ssh-key.yml').read_text()
    for name in ('STATE_GET=', 'STATE_SET=', 'STATE_CLEAR='):
        assert name in wf
    assert 'gh variable set SSH_ROTATION_STATE --env contabo-k3s' in wf
    assert 'gh variable delete SSH_ROTATION_STATE --env contabo-k3s' in wf
    assert 'environments/contabo-k3s/variables" --silent' in wf      # checked before any node is touched
    assert 'permission-environments: write' in wf
