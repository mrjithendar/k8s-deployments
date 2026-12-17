"""contabo-k3s/alertmanager-webhook-token.sh (KAN-188 item 36): the Infrastructure job makes Alertmanager's webhook
token once and puts the same value in both Secrets, never printing it. Runs against a stand-in kubectl."""
import base64
import json
import os
from pathlib import Path
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'contabo-k3s/alertmanager-webhook-token.sh'
JOB = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())['jobs']['infrastructure']


@pytest.fixture
def cluster(tmp_path):
    """A stand-in kubectl: Secrets are files store/<namespace>_<name> holding the token's base64."""
    store = tmp_path / 'store'
    store.mkdir()
    bin_dir = tmp_path / 'bin'
    bin_dir.mkdir()
    (bin_dir / 'kubectl').write_text(r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/kubectl.log"
ns=""; args=("$@")
for i in "${!args[@]}"; do [[ "${args[$i]}" == -n ]] && ns="${args[$((i+1))]}"; done
case " $* " in
  *" get namespace jithendar "*) [[ -z "$FAKE_NO_SITE" ]] ;;
  *" get secret "*)
    name="$(printf '%s\n' "$@" | grep -A1 '^secret$' | tail -1)"
    [[ -f "$FAKE_DIR/store/${ns}_$name" ]] || exit 1
    cat "$FAKE_DIR/store/${ns}_$name" ;;
  *" create secret generic "*)
    name="$(printf '%s\n' "$@" | grep -A1 '^generic$' | tail -1)"
    file="$(printf '%s\n' "$@" | sed -n 's/^--from-file=token=//p')"
    printf '{"ns":"%s","name":"%s","token":"%s"}' "$ns" "$name" "$(base64 -w0 < "$file")" ;;
  *" apply -f - "*)
    doc="$(cat)"; ns="$(jq -r .ns <<<"$doc")"; name="$(jq -r .name <<<"$doc")"
    jq -r .token <<<"$doc" > "$FAKE_DIR/store/${ns}_$name" ;;
esac
''')
    (bin_dir / 'kubectl').chmod(0o755)
    return tmp_path


def put(cluster, ns, name, token):
    (cluster / 'store' / f'{ns}_{name}').write_text(base64.b64encode(token.encode()).decode())


def get(cluster, ns, name):
    path = cluster / 'store' / f'{ns}_{name}'
    return base64.b64decode(path.read_text()).decode() if path.exists() else None


def run(cluster, action, **extra):
    env = {'PATH': f'{cluster / "bin"}:{os.environ["PATH"]}', 'FAKE_DIR': str(cluster), 'ACTION': action,
           'FAKE_NO_SITE': '', **extra}
    result = subprocess.run(['bash', str(SCRIPT)], env=env, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result.stderr
    return result


def test_the_infrastructure_job_runs_it_with_the_prerequisites():
    run_text = next(s for s in JOB['steps'] if s.get('name') == 'Prerequisites on the cluster')['run']
    assert 'bash contabo-k3s/alertmanager-webhook-token.sh' in run_text
    assert run_text.index('monitoring-auth') < run_text.index('alertmanager-webhook-token.sh')


def test_an_apply_with_neither_secret_writes_one_new_token_to_both_and_prints_only_its_mask(cluster):
    result = run(cluster, 'apply')
    am, site = get(cluster, 'monitoring', 'alertmanager-webhook'), get(cluster, 'jithendar', 'jithendar-com-alertmanager')
    assert am and am == site and len(am) == 64 and int(am, 16) >= 0
    out = result.stdout.replace(f'::add-mask::{am}', '')
    assert am not in out and am not in result.stderr
    assert am not in (cluster / 'kubectl.log').read_text()


def test_one_existing_token_is_copied_to_the_other_secret(cluster):
    put(cluster, 'jithendar', 'jithendar-com-alertmanager', 'site-token')
    run(cluster, 'apply')
    assert get(cluster, 'monitoring', 'alertmanager-webhook') == 'site-token'
    put(cluster, 'monitoring', 'alertmanager-webhook', 'am-token')
    run(cluster, 'apply')
    assert get(cluster, 'jithendar', 'jithendar-com-alertmanager') == 'am-token'


def test_matching_tokens_are_left_alone(cluster):
    put(cluster, 'monitoring', 'alertmanager-webhook', 'same')
    put(cluster, 'jithendar', 'jithendar-com-alertmanager', 'same')
    result = run(cluster, 'apply')
    assert 'set in both Secrets' in result.stdout
    assert 'create secret' not in (cluster / 'kubectl.log').read_text()


def test_a_plan_writes_nothing(cluster):
    result = run(cluster, 'plan')
    assert 'an apply will generate a token' in result.stdout
    assert get(cluster, 'monitoring', 'alertmanager-webhook') is None
    assert 'create secret' not in (cluster / 'kubectl.log').read_text()


def test_no_site_namespace_yet_writes_nothing(cluster):
    run(cluster, 'apply', FAKE_NO_SITE='1')
    assert get(cluster, 'monitoring', 'alertmanager-webhook') is None
