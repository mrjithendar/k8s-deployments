"""KAN-254: RDP access is revoked explicitly, and a run reports success only once the gateway does what the file says.

contabo-k3s/allow-list.py decides the RDP intent (its own list, the admin fallback, "disabled", or nothing configured)
and rewrites and checks the gateway's DENY policy ubuntu-desktop-rdp-allowlist. The workflow steps are run here as
they are written, with a stand-in kubectl that keeps the policy in a file, so these tests exercise the real scripts.
All addresses are documentation or private ranges, never anyone's."""
import ipaddress
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'contabo-k3s/allow-list.py'
WORKFLOWS = ROOT / '.github/workflows'
CHART = ROOT / 'deploy/minikube/ubuntu-desktop'
FIXTURE = ROOT / 'tests/fixtures/ubuntu-desktop-values.yaml'

# The lists refuse the RFC 5737 ranges, so the "people" here are other reserved addresses that parse as public.
HOME, OFFICE, CAFE = '100.64.10.0/24', '100.64.20.5/32', '100.64.30.7/32'
STRANGER = '192.0.2.1'


def run(*args, stdin=''):
    return subprocess.run([sys.executable, '-I', str(SCRIPT), *args], input=stdin, capture_output=True, text=True)


def ok(*args, stdin=''):
    result = run(*args, stdin=stdin)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def intent(value, admin='[]'):
    return ok('rdp-intent', value, admin)


def chart_policy(cidrs):
    """ubuntu-desktop-rdp-allowlist as the chart writes it (authorizationpolicy.yaml), as the cluster returns it."""
    return {
        'apiVersion': 'security.istio.io/v1', 'kind': 'AuthorizationPolicy',
        'metadata': {'name': 'ubuntu-desktop-rdp-allowlist', 'namespace': 'istio-ingress', 'resourceVersion': '7'},
        'spec': {'selector': {'matchLabels': {'istio': 'ingressgateway'}}, 'action': 'DENY',
                 'rules': [{'to': [{'operation': {'ports': ['3389']}}],
                            'from': [{'source': {'notRemoteIpBlocks': cidrs}}]}]},
    }


def admits(policy, address):
    """The gateway's verdict, from the script's own evaluator."""
    code = ('import importlib.util, json, sys\n'
            f'spec = importlib.util.spec_from_file_location("allow_list", {str(SCRIPT)!r})\n'
            'm = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)\n'
            'print(json.dumps(m.admits(json.loads(sys.argv[1]), sys.argv[2])))')
    result = subprocess.run([sys.executable, '-I', '-c', code, json.dumps(policy), address],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def first(cidr):
    return str(ipaddress.ip_network(cidr).network_address)


# --- The three states are distinct -------------------------------------------------------------------------------

def test_missing_configuration_fallback_and_explicit_disable_are_distinct_intents():
    assert intent('', '[]') == {'mode': 'none', 'cidrs': []}
    assert intent('', json.dumps([HOME, '10.0.0.0/8', '2001:db8::/32'])) == {'mode': 'admin', 'cidrs': [HOME]}
    assert intent(OFFICE, json.dumps([HOME])) == {'mode': 'list', 'cidrs': [OFFICE]}
    # Disabled wins over the admin list: an explicit "nobody" is never filled in from elsewhere.
    for value in ('disabled', ' Disabled\n'):
        assert intent(value, json.dumps([HOME])) == {'mode': 'disabled', 'cidrs': []}
    # The old command still gives the list alone (an empty one for disabled).
    assert ok('rdp', 'disabled', json.dumps([HOME])) == []


def test_the_file_says_disabled_over_the_secret(tmp_path):
    script = tmp_path / 'allow-list.py'
    script.write_text(SCRIPT.read_text())
    (tmp_path / 'ip-allow-list.json').write_text(json.dumps({'admin': [HOME], 'rdp': 'disabled'}))
    result = subprocess.run([sys.executable, '-I', str(script), 'file', 'rdp', OFFICE], capture_output=True, text=True)
    assert result.returncode == 0 and result.stdout.strip() == 'disabled'
    assert '"disabled"' in result.stderr and OFFICE not in result.stderr
    (tmp_path / 'ip-allow-list.json').write_text(json.dumps({'admin': [HOME], 'rdp': 'off'}))
    result = subprocess.run([sys.executable, '-I', str(script), 'file', 'rdp', ''], capture_output=True, text=True)
    assert result.returncode == 1 and '"disabled"' in result.stderr


# --- The policy, against an address that had access --------------------------------------------------------------

def test_adding_a_network_lets_it_in_and_keeps_strangers_out():
    live = chart_policy([HOME, OFFICE])
    want = intent(json.dumps([HOME, OFFICE, CAFE]))
    new = ok('rdp-policy', json.dumps(want), stdin=json.dumps(live))
    assert new['metadata'] == live['metadata'] and new['spec']['selector'] == live['spec']['selector']
    assert all(admits(new, first(c)) for c in (HOME, OFFICE, CAFE))
    assert not admits(new, STRANGER)
    assert run('rdp-verify', json.dumps(want), json.dumps([HOME, OFFICE]), stdin=json.dumps(new)).returncode == 0


def test_removing_a_network_turns_it_away():
    live = chart_policy([HOME, OFFICE])
    assert admits(live, first(OFFICE))
    before = ok('rdp-admitted', stdin=json.dumps(live))
    assert before == [HOME, OFFICE]
    want = intent(json.dumps([HOME]))
    new = ok('rdp-policy', json.dumps(want), stdin=json.dumps(live))
    assert admits(new, first(HOME)) and not admits(new, first(OFFICE))
    assert run('rdp-verify', json.dumps(want), json.dumps(before), stdin=json.dumps(new)).returncode == 0
    # The policy left as it was is not taken for the removal.
    stale = run('rdp-verify', json.dumps(want), json.dumps(before), stdin=json.dumps(live))
    assert stale.returncode == 1 and ('still get through' in stale.stderr or 'not the 1' in stale.stderr)


def test_explicit_disable_closes_the_port_to_an_address_that_had_access():
    live = chart_policy([HOME, OFFICE])
    before = ok('rdp-admitted', stdin=json.dumps(live))
    off = intent('disabled')
    new = ok('rdp-policy', json.dumps(off), stdin=json.dumps(live))
    assert new['spec']['action'] == 'DENY'
    assert new['spec']['rules'] == [{'to': [{'operation': {'ports': ['3389']}}]}]
    assert not any(admits(new, first(c)) for c in before) and not admits(new, STRANGER)
    assert ok('rdp-admitted', stdin=json.dumps(new)) == []
    assert run('rdp-verify', json.dumps(off), json.dumps(before), stdin=json.dumps(new)).returncode == 0
    # A disable that did not reach the cluster fails, and the message names no address.
    failed = run('rdp-verify', json.dumps(off), json.dumps(before), stdin=json.dumps(live))
    assert failed.returncode == 1 and '::error::' in failed.stderr
    assert not any(first(c) in failed.stderr for c in (HOME, OFFICE))


def test_an_empty_list_is_never_written_as_a_revocation():
    result = run('rdp-policy', json.dumps(intent('')), stdin=json.dumps(chart_policy([HOME])))
    assert result.returncode == 1 and '"rdp": "disabled"' in result.stderr


def test_re_enabling_after_a_disable_restores_the_allow_rule():
    disabled = ok('rdp-policy', json.dumps(intent('disabled')), stdin=json.dumps(chart_policy([HOME])))
    back = ok('rdp-policy', json.dumps(intent(json.dumps([HOME]))), stdin=json.dumps(disabled))
    assert back['spec']['rules'] == chart_policy([HOME])['spec']['rules']
    assert admits(back, first(HOME)) and not admits(back, STRANGER)


def test_an_allow_policy_or_unknown_source_fields_are_refused():
    allow = chart_policy([HOME])
    allow['spec']['action'] = 'ALLOW'
    assert run('rdp-policy', json.dumps(intent('disabled')), stdin=json.dumps(allow)).returncode == 1
    odd = chart_policy([HOME])
    odd['spec']['rules'][0]['from'][0]['source']['principals'] = ['x']
    assert run('rdp-verify', json.dumps(intent(json.dumps([HOME]))), '[]', stdin=json.dumps(odd)).returncode == 1


# --- The workflow steps, with a stand-in kubectl -----------------------------------------------------------------

KUBECTL = r'''#!/usr/bin/env bash
# Keeps ubuntu-desktop-rdp-allowlist in $STATE/policy.json and the RDP Gateway as $STATE/listener.
set -euo pipefail
args="$*"
case "$args" in
  *"get authorizationpolicy ubuntu-desktop-rdp-allowlist"*)
    [[ -f "$STATE/read-fails" ]] && exit 1
    [[ -f "$STATE/policy.json" ]] && cat "$STATE/policy.json"; exit 0 ;;
  *"get authorizationpolicy"*) exit 0 ;;   # the admin policies: not on this cluster
  *"get gateways.networking.istio.io ubuntu-desktop-rdp"*)
    [[ -f "$STATE/listener" ]] && echo gateway.networking.istio.io/ubuntu-desktop-rdp; exit 0 ;;
  *"replace -f -"*)
    [[ -f "$STATE/replace-fails" ]] && exit 1
    body="$(cat)"; echo replaced >> "$STATE/log"
    [[ -f "$STATE/replace-ignored" ]] || printf '%s' "$body" > "$STATE/policy.json"; exit 0 ;;
esac
echo "unexpected kubectl $args" >&2; exit 2
'''


def step_script(workflow, name):
    jobs = yaml.safe_load((WORKFLOWS / workflow).read_text())['jobs']
    for job in jobs.values():
        for step in job['steps']:
            if step.get('name') == name:
                return step['run']
    raise AssertionError(name)


@pytest.fixture
def cluster(tmp_path):
    bindir = tmp_path / 'bin'
    bindir.mkdir()
    (bindir / 'kubectl').write_text(KUBECTL)
    (bindir / 'kubectl').chmod(0o755)
    state = tmp_path / 'state'
    state.mkdir()

    def run_step(script, env, policy=None, listener=False, **flags):
        if policy is not None:
            (state / 'policy.json').write_text(json.dumps(policy))
        if listener:
            (state / 'listener').write_text('')
        for flag in flags:
            (state / flag.replace('_', '-')).write_text('')
        out, summary = tmp_path / 'out', tmp_path / 'summary'
        out.write_text('')
        summary.write_text('')
        full = {**os.environ, 'PATH': f'{bindir}:{os.environ["PATH"]}', 'STATE': str(state),
                'GITHUB_OUTPUT': str(out), 'GITHUB_STEP_SUMMARY': str(summary), 'GITHUB_ENV': str(tmp_path / 'env'),
                **env}
        result = subprocess.run(['bash', '-c', script], cwd=ROOT, env=full, capture_output=True, text=True)
        live = json.loads((state / 'policy.json').read_text()) if (state / 'policy.json').exists() else None
        outputs = dict(line.split('=', 1) for line in out.read_text().splitlines() if '=' in line)
        return result, live, outputs

    return run_step


def quick(cluster, rdp_value, **kwargs):
    env = {'ADMIN_LIST': json.dumps([HOME]), 'RDP_INTENT': json.dumps(intent(rdp_value))}
    return cluster(step_script('update-ip-allow-list.yml', "Update the gateway's allow-lists"), env, **kwargs)


def test_quick_update_adds_and_removes_and_verifies(cluster):
    result, live, out = quick(cluster, json.dumps([HOME, CAFE]), policy=chart_policy([HOME, OFFICE]), listener=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert out['rdp-result'] == 'updated'
    assert admits(live, first(CAFE)) and not admits(live, first(OFFICE)) and not admits(live, STRANGER)


def test_quick_update_disable_revokes_a_previously_allowed_address(cluster):
    result, live, out = quick(cluster, 'disabled', policy=chart_policy([HOME, OFFICE]), listener=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert out['rdp-result'] == 'revoked'
    assert not admits(live, first(HOME)) and not admits(live, first(OFFICE))
    printed = [line for line in (result.stdout + result.stderr).splitlines() if not line.startswith('::add-mask::')]
    assert not any(first(c) in line for c in (HOME, OFFICE) for line in printed)


def test_quick_update_with_nothing_configured_and_an_existing_policy_fails_and_changes_nothing(cluster):
    old = chart_policy([HOME, OFFICE])
    result, live, out = quick(cluster, '', policy=old, listener=True)
    assert result.returncode != 0
    assert 'not a revocation' in result.stdout and '"rdp": "disabled"' in result.stdout
    assert live == old and 'rdp-result' not in out


def test_quick_update_with_nothing_configured_and_nothing_deployed_is_already_off(cluster):
    result, _, out = quick(cluster, '')
    assert result.returncode == 0, result.stdout + result.stderr
    assert out['rdp-result'] == 'already-off'


@pytest.mark.parametrize('flag', ['replace_fails', 'replace_ignored', 'read_fails'])
def test_a_failed_or_unapplied_revocation_is_never_reported_as_success(cluster, flag):
    result, _, out = quick(cluster, 'disabled', policy=chart_policy([HOME]), listener=True, **{flag: True})
    assert result.returncode != 0 and '::error::' in result.stdout + result.stderr
    assert 'rdp-result' not in out


def test_a_listener_without_its_allow_list_fails(cluster):
    result, _, _ = quick(cluster, 'disabled', listener=True)
    assert result.returncode != 0 and 'open to everyone' in result.stdout


# --- The next infrastructure apply ---------------------------------------------------------------------------------

def apply_check(cluster, mode, cidrs, **kwargs):
    script = step_script('create-contabo-k3s.yml', 'Ubuntu desktop')
    script = script.replace('bash deploy/minikube/ubuntu-desktop/desktop-ctl.sh verify 2>&1 | sed -u -E "$REDACT"', ':')
    env = {'RDP_MODE': mode, 'TF_VAR_ubuntu_desktop_rdp_allowed_cidrs': json.dumps(cidrs), 'REDACT': ''}
    return cluster(script, env, **kwargs)


def test_the_apply_after_a_quick_disable_must_leave_no_listener(cluster):
    # The quick update closed the port; the apply's chart, with an empty list, removes the listener and policy.
    disabled = ok('rdp-policy', json.dumps(intent('disabled')), stdin=json.dumps(chart_policy([HOME])))
    result, _, _ = apply_check(cluster, 'disabled', [], policy=disabled, listener=True)
    assert result.returncode != 0 and 'should be off' in result.stdout


def test_the_apply_reconciles_disabled_and_missing_configuration(cluster):
    for mode in ('disabled', 'none'):
        result, _, _ = apply_check(cluster, mode, [])
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'Direct RDP is off on the cluster' in result.stdout


def test_the_apply_checks_the_list_it_wrote(cluster):
    result, _, _ = apply_check(cluster, 'list', [HOME, OFFICE], policy=chart_policy([HOME, OFFICE]), listener=True)
    assert result.returncode == 0, result.stdout + result.stderr
    # A quick disable that the apply did not reconcile is caught.
    disabled = ok('rdp-policy', json.dumps(intent('disabled')), stdin=json.dumps(chart_policy([HOME])))
    result, _, _ = apply_check(cluster, 'list', [HOME], policy=disabled, listener=True)
    assert result.returncode != 0


def test_the_apply_and_the_quick_update_read_the_same_intent():
    create = (WORKFLOWS / 'create-contabo-k3s.yml').read_text()
    update = (WORKFLOWS / 'update-ip-allow-list.yml').read_text()
    assert 'allow-list.py rdp-intent "$RDP_ALLOWED_CIDRS" "$cidrs"' in create
    assert 'allow-list.py rdp-intent "$RDP_ALLOWED_CIDRS" "$admin"' in update
    assert 'echo "RDP_MODE=$rdp_mode"' in create
    assert 'allow-list.py rdp ' not in create + update


@pytest.mark.skipif(shutil.which('helm') is None, reason='helm is not installed')
def test_the_quick_update_writes_the_same_rule_as_the_chart():
    rendered = subprocess.run(['helm', 'template', 'ubuntu-desktop', str(CHART), '-n', 'ubuntu-desktop', '-f',
                               str(FIXTURE), '--set-json', f'rdp.allowedCidrs={json.dumps([HOME, OFFICE])}'],
                              capture_output=True, text=True, check=True).stdout
    (chart,) = [d for d in yaml.safe_load_all(rendered) if d and d['kind'] == 'AuthorizationPolicy']
    quick_rules = ok('rdp-policy', json.dumps(intent(json.dumps([HOME, OFFICE]))),
                     stdin=json.dumps(chart_policy(['100.64.99.0/24'])))['spec']['rules']
    assert quick_rules == chart['spec']['rules']
    assert chart['spec']['action'] == 'DENY'
