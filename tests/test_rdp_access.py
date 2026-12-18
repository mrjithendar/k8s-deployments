"""KAN-254: direct RDP has one explicit off switch ("rdp": "disabled" in contabo-k3s/ip-allow-list.json), which the fast
update (Update IP allow-list, contabo-k3s/rdp-access.sh apply) and the next infrastructure apply (Terraform, the chart
deploy/minikube/ubuntu-desktop, contabo-k3s/rdp-access.sh check) both honour; missing configuration and the fallback to
the admin list behave differently from it; and a revocation that failed or did not take never ends green.

The cluster is a stand-in kubectl that keeps the two objects rdp-access.sh touches in a folder, and the policies are
the ones the chart renders. Addresses here are documentation ones (RFC 5737) for the gateway's policies, and
benchmarking ones (198.18.0.0/15, RFC 2544) where allow-list.py refuses the documentation ranges."""
import ipaddress
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
ALLOW_LIST = ROOT / 'contabo-k3s/allow-list.py'
RDP_ACCESS = ROOT / 'contabo-k3s/rdp-access.sh'
CHART = ROOT / 'deploy/minikube/ubuntu-desktop'
FIXTURE = ROOT / 'tests/fixtures/ubuntu-desktop-values.yaml'
WORKFLOWS = ROOT / '.github/workflows'

PREVIOUSLY_ALLOWED = '198.51.100.7'
OTHER = '203.0.113.9'

FAKE_KUBECTL = r'''#!/usr/bin/env python3
"""kubectl for tests: get/replace of one AuthorizationPolicy and one Gateway, kept as files in $FAKE_KUBE."""
import json, os, sys
state = os.environ['FAKE_KUBE']
args = sys.argv[1:]
with open(os.path.join(state, 'calls.log'), 'a') as log:
    log.write(' '.join(args) + '\n')
verb = next(a for a in args if a in ('get', 'replace'))
files = {'authorizationpolicies.security.istio.io': 'policy.json', 'gateways.networking.istio.io': 'gateway.json'}
if verb == 'get':
    kind = args[args.index('get') + 1]
    if os.environ.get('FAKE_GET_FAIL') == kind:
        sys.exit('error: the server is unavailable')
    path = os.path.join(state, files[kind])
    if not os.path.exists(path):
        sys.exit(0)  # --ignore-not-found
    obj = json.load(open(path))
    # The API server's own key order (sorted), not the order the object was written in.
    print(json.dumps(obj, sort_keys=True) if '-o' in args and args[args.index('-o') + 1] == 'json'
          else f"gateway.networking.istio.io/{obj['metadata']['name']}")
else:
    obj = json.load(sys.stdin)
    mode = os.environ.get('FAKE_REPLACE')
    if mode == 'fail':
        sys.exit('Error from server (Conflict): the object has been modified')
    path = os.path.join(state, 'policy.json')
    current = json.load(open(path))
    if obj['metadata'].get('resourceVersion') != current['metadata'].get('resourceVersion'):
        sys.exit('Error from server (Conflict): the object has been modified')
    if mode != 'ignore':  # ignore: accepted, but something put the old rules back
        obj['metadata']['resourceVersion'] = str(int(current['metadata']['resourceVersion']) + 1)
        json.dump(obj, open(path, 'w'))
    print(f"authorizationpolicy.security.istio.io/{obj['metadata']['name']} replaced")
'''


# --- the chart and the gateway's semantics ------------------------------------------------------------------------

def render(*args: str) -> dict[str, dict]:
    r = subprocess.run(['helm', 'template', 'ubuntu-desktop', str(CHART), '-n', 'ubuntu-desktop', '-f', str(FIXTURE),
                        *args], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return {d['kind']: d for d in yaml.safe_load_all(r.stdout) if d}


def allowed(*cidrs: str) -> dict[str, dict]:
    """What the infrastructure apply renders for an RDP list (var.ubuntu_desktop_rdp_allowed_cidrs)."""
    return render('--set-json', f'rdp.allowedCidrs={json.dumps(list(cidrs))}')


def disabled() -> dict[str, dict]:
    """What the infrastructure apply renders for "rdp": "disabled" (var.ubuntu_desktop_rdp_disabled)."""
    return render('--set-json', 'rdp.allowedCidrs=[]', '--set', 'rdp.disabled=true')


def denied(policy: dict | None, ip: str, port: int = 3389) -> bool:
    """Istio's DENY: a rule matches when one of its operations and one of its sources match (absent: any)."""
    if policy is None:
        return False
    assert policy['spec']['action'] == 'DENY'
    for rule in policy['spec']['rules']:
        to = not rule.get('to') or any(str(port) in t['operation']['ports'] for t in rule['to'])
        sources = [f['source'] for f in rule.get('from', [])]
        # Istio's validation refuses a source with no field ("`from.source` must not be empty").
        assert all(sources), 'an empty source'
        frm = not sources or any(not any(ipaddress.ip_address(ip) in ipaddress.ip_network(b)
                                         for b in s['notRemoteIpBlocks']) for s in sources)
        if to and frm:
            return True
    return False


class Cluster:
    """The gateway's RDP objects, as kubectl sees them."""

    def __init__(self, path: Path):
        self.path = path
        (path / 'bin').mkdir(parents=True, exist_ok=True)
        kubectl = path / 'bin/kubectl'
        kubectl.write_text(FAKE_KUBECTL)
        kubectl.chmod(0o755)

    def load(self, docs: dict[str, dict]):
        """The objects an infrastructure apply leaves: Helm creates, updates and deletes them to match the render."""
        for kind, name in (('AuthorizationPolicy', 'policy.json'), ('Gateway', 'gateway.json')):
            target = self.path / name
            if kind in docs:
                old = json.loads(target.read_text()) if target.exists() else None
                obj = json.loads(json.dumps(docs[kind]))
                version = int(old['metadata']['resourceVersion']) + 1 if old else 1
                obj['metadata']['resourceVersion'] = str(version)
                target.write_text(json.dumps(obj))
            elif target.exists():
                target.unlink()
        return self

    @property
    def policy(self) -> dict | None:
        p = self.path / 'policy.json'
        return json.loads(p.read_text()) if p.exists() else None

    @property
    def listener(self) -> bool:
        return (self.path / 'gateway.json').exists()

    def reachable(self, ip: str) -> bool:
        return self.listener and not denied(self.policy, ip)

    def writes(self) -> int:
        log = self.path / 'calls.log'
        return sum(line.startswith('replace') for line in log.read_text().splitlines()) if log.exists() else 0

    def run(self, action: str, mode: str, cidrs=(), **env: str) -> subprocess.CompletedProcess:
        out, summary = self.path / 'output', self.path / 'summary'
        out.write_text('')
        summary.write_text('')
        environment = {**os.environ, 'PATH': f"{self.path / 'bin'}{os.pathsep}{os.environ['PATH']}",
                       'FAKE_KUBE': str(self.path), 'RDP_MODE': mode, 'RDP_LIST': json.dumps(list(cidrs)),
                       'GITHUB_OUTPUT': str(out), 'GITHUB_STEP_SUMMARY': str(summary), **env}
        r = subprocess.run(['bash', str(RDP_ACCESS), action], capture_output=True, text=True, env=environment)
        r.result = dict(line.split('=', 1) for line in out.read_text().splitlines()).get('rdp-result')
        r.summary = summary.read_text()
        return r


def cluster(tmp_path: Path, docs: dict[str, dict] | None = None) -> Cluster:
    c = Cluster(tmp_path / 'cluster')
    return c.load(docs) if docs is not None else c


def rules(policy: dict) -> str:
    return json.dumps(policy['spec']['rules'], sort_keys=True)


# --- allow-list.py rdp-access: one place says where the list comes from --------------------------------------------

def rdp_access(tmp_path: Path, content: str | None, secret: str = '', admin: str = '[]') -> subprocess.CompletedProcess:
    """allow-list.py next to an ip-allow-list.json of our own, as it reads the one next to it in the repository."""
    folder = tmp_path / 'repo'
    folder.mkdir(exist_ok=True)
    (folder / 'allow-list.py').write_text(ALLOW_LIST.read_text())
    listed = folder / 'ip-allow-list.json'
    if content is None:
        listed.unlink(missing_ok=True)
    else:
        listed.write_text(content)
    return subprocess.run([sys.executable, '-I', str(folder / 'allow-list.py'), 'rdp-access', secret, admin],
                          capture_output=True, text=True)


def test_missing_configuration_fallback_and_explicit_disable_are_distinct_modes(tmp_path):
    admin = json.dumps(['198.18.1.0/24', '10.0.0.0/8', '2001:db8::/32'])
    for content, secret, want in (
        # The switch wins over everything else, and gives no address.
        ('{"admin": [], "rdp": "disabled"}', '198.18.0.9', ('disabled', [])),
        ('{"admin": [], "rdp": ["198.18.0.7"]}', '198.18.0.9', ('file', ['198.18.0.7/32'])),
        ('{"admin": [], "rdp": []}', '198.18.0.9', ('secret', ['198.18.0.9/32'])),
        # An empty "rdp" list is never a revocation: it falls back to the admin list's IPv4 /16-or-narrower entries.
        ('{"admin": [], "rdp": []}', '', ('admin', ['198.18.1.0/24'])),
        (None, '', ('admin', ['198.18.1.0/24'])),
    ):
        r = rdp_access(tmp_path, content, secret, admin)
        assert r.returncode == 0, (content, r.stderr)
        got = json.loads(r.stdout)
        assert (got['mode'], got['cidrs']) == want, content
        assert '198.18.' not in r.stderr  # the source is named, never the addresses
    r = rdp_access(tmp_path, '{"admin": [], "rdp": []}', '', json.dumps(['2001:db8::1/128', '10.0.0.0/8']))
    assert json.loads(r.stdout) == {'mode': 'none', 'cidrs': []}
    assert 'missing' in r.stderr
    assert 'fallback' in rdp_access(tmp_path, '{"rdp": []}', '', admin).stderr
    assert 'turned off' in rdp_access(tmp_path, '{"rdp": "disabled"}').stderr


def test_the_off_switch_is_only_the_string_disabled_in_the_file(tmp_path):
    for content in ('{"rdp": "off"}', '{"rdp": false}', '{"rdp": "Disabled"}', '{"rdp": ["disabled"]}'):
        r = rdp_access(tmp_path, content, '198.18.0.9')
        assert r.returncode == 1 and '::error::' in r.stderr, content
    # The secret is a list of addresses, not a second switch.
    r = rdp_access(tmp_path, '{"rdp": []}', 'disabled')
    assert r.returncode == 1 and '::error::UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS' in r.stderr
    # The older reader of the file stops instead of taking the switch as an empty list (which falls back).
    folder = tmp_path / 'repo'
    (folder / 'ip-allow-list.json').write_text('{"admin": [], "rdp": "disabled"}')
    r = subprocess.run([sys.executable, '-I', str(folder / 'allow-list.py'), 'file', 'rdp', '198.18.0.9'],
                       capture_output=True, text=True)
    assert r.returncode == 1 and 'rdp-access' in r.stderr and '198.18.0.9' not in r.stdout


# --- the fast update: contabo-k3s/rdp-access.sh apply --------------------------------------------------------------

def test_adding_and_removing_a_cidr(tmp_path):
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    assert c.reachable(PREVIOUSLY_ALLOWED) and not c.reachable(OTHER)

    r = c.run('apply', 'file', [f'{PREVIOUSLY_ALLOWED}/32', '203.0.113.0/24'])
    assert r.returncode == 0 and r.result == 'applied', r.stdout + r.stderr
    assert c.reachable(PREVIOUSLY_ALLOWED) and c.reachable(OTHER) and not c.reachable('192.0.2.1')
    # The same policy that the infrastructure apply renders for that list.
    assert rules(c.policy) == rules(allowed(f'{PREVIOUSLY_ALLOWED}/32', '203.0.113.0/24')['AuthorizationPolicy'])

    r = c.run('apply', 'file', ['203.0.113.0/24'])
    assert r.returncode == 0 and r.result == 'applied'
    assert not c.reachable(PREVIOUSLY_ALLOWED) and c.reachable(OTHER)
    assert c.writes() == 2
    assert PREVIOUSLY_ALLOWED not in r.stdout + r.stderr + r.summary and '203.0.113' not in r.stdout + r.stderr


def test_explicit_disable_revokes_a_previously_allowed_address(tmp_path):
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32', '203.0.113.0/24'))
    assert c.reachable(PREVIOUSLY_ALLOWED)
    r = c.run('apply', 'disabled')
    assert r.returncode == 0 and r.result == 'revoked', r.stdout + r.stderr
    # The listener is still there until the infrastructure apply; the gateway's policy closes 3389 to everyone.
    assert c.listener and not c.reachable(PREVIOUSLY_ALLOWED) and not c.reachable(OTHER)
    assert denied(c.policy, PREVIOUSLY_ALLOWED) and not denied(c.policy, PREVIOUSLY_ALLOWED, port=443)
    assert 'revoked' in r.summary


def test_an_empty_effective_list_with_an_existing_policy_fails_and_changes_nothing(tmp_path):
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    before = c.policy
    r = c.run('apply', 'none')
    assert r.returncode == 1 and r.result == 'unchanged'
    assert '::error::' in r.stdout and 'not a revocation' in r.stdout and '"rdp": "disabled"' in r.stdout
    assert c.writes() == 0 and c.policy == before and c.reachable(PREVIOUSLY_ALLOWED)


def test_the_admin_fallback_is_applied_and_named(tmp_path):
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    r = c.run('apply', 'admin', ['203.0.113.0/24'])
    assert r.returncode == 0 and r.result == 'applied'
    assert '::notice::The RDP list is a fallback' in r.stdout
    assert c.reachable(OTHER) and not c.reachable(PREVIOUSLY_ALLOWED)


def test_a_revocation_that_fails_or_does_not_take_is_never_success(tmp_path):
    for n, env in enumerate(({'FAKE_REPLACE': 'fail'}, {'FAKE_REPLACE': 'ignore'},
                             {'FAKE_GET_FAIL': 'authorizationpolicies.security.istio.io'},
                             {'FAKE_GET_FAIL': 'gateways.networking.istio.io'})):
        c = cluster(tmp_path / str(n), allowed(f'{PREVIOUSLY_ALLOWED}/32'))
        r = c.run('apply', 'disabled', **env)
        assert r.returncode == 1 and r.result == 'failed', (env, r.stdout, r.stderr)
        assert '::error::' in r.stdout and 'revoked' not in r.summary.replace('NOT revoked', '')
        assert c.reachable(PREVIOUSLY_ALLOWED), env  # and it says so: the address is still let in


def test_a_listener_without_its_policy_is_never_called_off(tmp_path):
    docs = allowed(f'{PREVIOUSLY_ALLOWED}/32')
    del docs['AuthorizationPolicy']
    c = cluster(tmp_path, docs)
    for mode, cidrs in (('disabled', []), ('file', ['203.0.113.0/24'])):
        r = c.run('apply', mode, cidrs)
        assert r.returncode == 1 and r.result == 'failed', mode
    # Nothing on the gateway at all: direct RDP is already off, which disable confirms.
    c = cluster(tmp_path / 'empty', allowed())
    r = c.run('apply', 'disabled')
    assert r.returncode == 0 and r.result == 'off' and c.writes() == 0


# --- the next infrastructure apply: Terraform's rdp.disabled, the chart, rdp-access.sh check ------------------------

def test_the_next_infrastructure_apply_reconciles_to_the_same_revocation(tmp_path):
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    assert c.run('apply', 'disabled').result == 'revoked'
    revoked = c.policy

    docs = disabled()
    # The chart keeps the policy the fast update wrote (same name, selector and rules) and drops the listener.
    ap = docs['AuthorizationPolicy']
    assert ap['metadata']['name'] == revoked['metadata']['name'] == 'ubuntu-desktop-rdp-allowlist'
    assert ap['spec']['selector'] == revoked['spec']['selector'] and ap['spec']['action'] == 'DENY'
    assert rules(ap) == rules(revoked)
    assert not {'Gateway', 'VirtualService', 'Service', 'EnvoyFilter'} & set(docs)
    assert docs['NetworkPolicy']['spec']['ingress'] == []

    c.load(docs)
    assert not c.listener and not c.reachable(PREVIOUSLY_ALLOWED)
    r = c.run('check', 'disabled')
    assert r.returncode == 0 and r.result == 'off', r.stdout + r.stderr
    assert c.writes() == 1  # check never writes


def test_check_after_the_apply_fails_when_the_revocation_did_not_apply(tmp_path):
    # The apply left the listener and the old allow-list: "disabled" was not applied.
    c = cluster(tmp_path, allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    r = c.run('check', 'disabled')
    assert r.returncode == 1 and r.result == 'failed' and 'NOT revoked' in r.stdout
    # Listener still there with a deny-all policy: the apply did not remove it.
    assert c.run('apply', 'disabled').result == 'revoked'
    r = c.run('check', 'disabled')
    assert r.returncode == 1 and r.result == 'failed' and 'still listens' in r.stdout
    # With a list, check compares the gateway with it.
    c = cluster(tmp_path / 'listed', allowed('203.0.113.0/24'))
    assert c.run('check', 'file', ['203.0.113.0/24']).result == 'applied'
    assert c.run('check', 'file', [f'{PREVIOUSLY_ALLOWED}/32']).result == 'failed'


def test_turning_rdp_back_on_after_a_revocation(tmp_path):
    c = cluster(tmp_path, disabled())
    # The fast update puts the list in the policy; the listener needs the infrastructure apply, and the run says so.
    r = c.run('apply', 'file', [f'{PREVIOUSLY_ALLOWED}/32'])
    assert r.returncode == 0 and r.result == 'needs-apply' and '::warning::' in r.stdout
    assert rules(c.policy) == rules(allowed(f'{PREVIOUSLY_ALLOWED}/32')['AuthorizationPolicy'])
    c.load(allowed(f'{PREVIOUSLY_ALLOWED}/32'))
    assert c.reachable(PREVIOUSLY_ALLOWED)
    assert c.run('check', 'file', [f'{PREVIOUSLY_ALLOWED}/32']).result == 'applied'


def test_the_chart_takes_the_switch_or_a_list_never_both():
    for args, words in ((['--set', 'rdp.disabled=true'], 'rdp.disabled is true but rdp.allowedCidrs has entries'),
                        (['--set', 'rdp.disabled=maybe'], 'rdp.disabled must be true or false')):
        r = subprocess.run(['helm', 'template', 'ubuntu-desktop', str(CHART), '-f', str(FIXTURE), *args],
                           capture_output=True, text=True)
        assert r.returncode != 0 and words in r.stderr, args
    # Without the switch, an empty list renders no policy at all, as before.
    assert 'AuthorizationPolicy' not in allowed()
    tf = (ROOT / 'minikube-infrastructure/ubuntu-desktop.tf').read_text()
    assert 'disabled = var.ubuntu_desktop_rdp_disabled' in tf
    assert '!var.ubuntu_desktop_rdp_disabled || length(local.rdp_allowed_cidrs) == 0' in tf


# --- the workflows use the one switch, and leave the admin, Redis and PostgreSQL lists as they were ---------------

def steps(workflow: str) -> dict[str, dict]:
    wf = yaml.safe_load((WORKFLOWS / workflow).read_text())
    return {s.get('name', s.get('uses')): s for job in wf['jobs'].values() for s in job['steps']}


def test_update_ip_allow_list_revokes_through_rdp_access_and_keeps_the_admin_lists():
    s = steps('update-ip-allow-list.yml')
    read = s['Read the lists']['run']
    assert 'allow-list.py rdp-access "$RDP_ALLOWED_CIDRS" "$admin"' in read and 'RDP_MODE=%s' in read
    assert 'allow-list.py file rdp' not in read
    update = s["Update the gateway's allow-lists"]
    assert update['id'] == 'update'
    run = update['run']
    assert 'bash contabo-k3s/rdp-access.sh apply' in run
    assert 'left as it is' not in run and 'update ubuntu-desktop-rdp-allowlist' not in run
    # The admin policies: the same names, the same rewrite of notRemoteIpBlocks only.
    assert 'for name in postgres-tcp-allowlist postgres-ui-allowlist redis-tcp-allowlist redis-ui-allowlist; do' in run
    assert ('.spec.rules |= map(.from |= ((. // []) | map(if .source.notRemoteIpBlocks then '
            '.source.notRemoteIpBlocks = $ips else . end)))') in run
    assert 'update "$name" "$ADMIN_LIST" || true' in run


def test_create_contabo_k3s_passes_the_switch_and_checks_the_gateway_after_apply():
    s = steps('create-contabo-k3s.yml')
    infra = [step for name, step in s.items() if name == 'Check settings' and 'RDP_ALLOWED_CIDRS' in step.get('env', {})]
    (check,) = infra
    run = check['run']
    assert 'allow-list.py rdp-access "$RDP_ALLOWED_CIDRS" "$cidrs"' in run
    assert 'echo "TF_VAR_ubuntu_desktop_rdp_disabled=$([[ "$rdp_mode" == disabled ]] && echo true || echo false)"' in run
    assert 'TF_VAR_postgres_allowed_ips=$cidrs' in run and 'TF_VAR_redis_allowed_ips=$cidrs' in run
    # The RDP entries are masked before they reach GITHUB_ENV.
    assert run.index('<<<"$rdp")') < run.index('echo "RDP_LIST=$rdp"')
    desktop = s['Ubuntu desktop']
    assert 'bash contabo-k3s/rdp-access.sh check' in desktop['run'] and 'apply' in desktop['if']


def test_no_workflow_reads_the_rdp_list_another_way():
    for path in WORKFLOWS.glob('*.yml'):
        text = path.read_text()
        assert 'allow-list.py file rdp' not in text and 'allow-list.py rdp "' not in text, path.name


def test_the_script_parses_and_needs_jq():
    assert subprocess.run(['bash', '-n', str(RDP_ACCESS)]).returncode == 0
    assert shutil.which('jq')
    assert os.access(RDP_ACCESS, os.X_OK)
