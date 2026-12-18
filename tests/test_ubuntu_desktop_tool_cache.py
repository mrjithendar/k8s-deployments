"""The desktop's tool cache (KAN-255, deploy/minikube/ubuntu-desktop-tool-cache, docs/contabo-worker-4-desktop.md,
Tool cache): one pod on the GUI node, never worker-3, out of the mesh, reachable only from the desktop's pod, its R2 keys
only in a Secret the workflow makes, and a desktop that installs through it with the internet as the fallback."""
from pathlib import Path
import re
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/ubuntu-desktop-tool-cache'
TOOLS = ROOT / 'deploy/minikube/ubuntu-desktop-tools'
WORKFLOW = ROOT / '.github/workflows/ubuntu-desktop-tool-cache.yml'
URL = 'http://tool-cache.ubuntu-desktop.svc.cluster.local:8080'


def helm(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(['helm', 'template', 'ubuntu-desktop-tool-cache', str(CHART), '-n', 'ubuntu-desktop', *args],
                          capture_output=True, text=True)


def render(*args: str) -> list[dict]:
    r = helm('--set', 'node=worker-4', '--set-json', 'egress.nodeAddresses=["203.0.113.4/32"]', *args)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def by(docs: list[dict], kind: str, name: str) -> dict:
    (d,) = [d for d in docs if d['kind'] == kind and d['metadata']['name'] == name]
    return d


def test_one_cache_pod_on_the_gui_node_from_ghcr_out_of_the_mesh():
    docs = render()
    assert sorted((d['kind'], d['metadata']['name']) for d in docs) == [
        ('Deployment', 'tool-cache'), ('NetworkPolicy', 'tool-cache'), ('NetworkPolicy', 'tool-cache-from-desktop'),
        ('PersistentVolumeClaim', 'tool-cache'), ('Service', 'tool-cache')]
    dep = by(docs, 'Deployment', 'tool-cache')['spec']
    # No replicas: a scale by hand survives an apply; Recreate, because the volume is ReadWriteOnce.
    assert 'replicas' not in dep and dep['strategy'] == {'type': 'Recreate'}
    pod = dep['template']['spec']
    assert pod['nodeSelector'] == {'moks.io/gui': 'true', 'kubernetes.io/hostname': 'worker-4'}
    assert dep['template']['metadata']['annotations']['sidecar.istio.io/inject'] == 'false'
    assert pod['automountServiceAccountToken'] is False
    assert pod['securityContext']['runAsNonRoot'] is True and pod['securityContext']['runAsUser'] == 10001
    (c,) = pod['containers']
    assert re.fullmatch(r'ghcr\.io/[a-z0-9/_-]+@sha256:[0-9a-f]{64}', c['image'])
    assert c['command'] == ['python3', '-m', 'app.tool_cache']
    assert c['securityContext'] == {'allowPrivilegeEscalation': False, 'readOnlyRootFilesystem': True,
                                    'capabilities': {'drop': ['ALL']}}
    assert c['envFrom'] == [{'secretRef': {'name': 'tool-cache-r2', 'optional': True}}]
    env = {e['name']: e['value'] for e in c['env']}
    assert env['LAB_TOOL_CACHE_MIRRORS'] == 'pypi,npm,terraform,apt,registry,brew' and env['LAB_TOOL_CACHE_PORT'] == '8080'
    assert not any('R2' in n for n in env), 'R2 settings come only from the Secret'
    assert c['readinessProbe']['httpGet']['path'] == c['livenessProbe']['httpGet']['path'] == '/healthz'
    assert c['resources']['limits']['memory'] == '1Gi'
    claim = by(docs, 'PersistentVolumeClaim', 'tool-cache')
    assert claim['metadata']['annotations']['helm.sh/resource-policy'] == 'keep'
    assert claim['spec']['storageClassName'] == 'local-path'
    assert claim['spec']['resources']['requests']['storage'] == '10Gi'
    svc = by(docs, 'Service', 'tool-cache')['spec']
    assert svc['type'] == 'ClusterIP' and svc['ports'][0]['port'] == 8080


def test_only_the_desktop_reaches_it_and_it_reaches_only_the_internet():
    docs = render()
    cache = by(docs, 'NetworkPolicy', 'tool-cache')['spec']
    assert set(cache['policyTypes']) == {'Ingress', 'Egress'}
    (rule,) = cache['ingress']
    assert rule['from'] == [{'podSelector': {'matchLabels': {'app.kubernetes.io/name': 'ubuntu-desktop',
                                                             'app.kubernetes.io/instance': 'ubuntu-desktop'}}}]
    assert rule['ports'] == [{'port': 8080, 'protocol': 'TCP'}]
    out = [r for r in cache['egress'] if any('ipBlock' in t for t in r['to'])]
    (internet,) = out
    (block,) = internet['to']
    assert block['ipBlock']['cidr'] == '0.0.0.0/0'
    assert {'10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16', '203.0.113.4/32'} <= set(block['ipBlock']['except'])
    assert sorted(p['port'] for p in internet['ports']) == [80, 443]
    desktop = by(docs, 'NetworkPolicy', 'tool-cache-from-desktop')['spec']
    assert desktop['policyTypes'] == ['Egress']
    assert desktop['podSelector']['matchLabels']['app.kubernetes.io/name'] == 'ubuntu-desktop'
    (rule,) = desktop['egress']
    assert rule['to'] == [{'podSelector': {'matchLabels': {'app.kubernetes.io/name': 'tool-cache',
                                                           'app.kubernetes.io/instance': 'ubuntu-desktop-tool-cache'}}}]


@pytest.mark.parametrize('args, message', [
    ((), 'node is not set'),
    (('--set', 'node=worker-3'), 'must not be worker-3'),
    (('--set', 'node=worker-4', '--set', 'image.repository=docker.io/library/python'), 'ghcr.io'),
    (('--set', 'node=worker-4', '--set', 'image.digest=latest'), 'image.digest'),
])
def test_it_refuses_to_render_without_its_node_off_worker_3_or_off_ghcr(args, message):
    r = helm(*args)
    assert r.returncode != 0 and message in r.stderr


def test_terraform_installs_it_next_to_the_desktop_on_its_node():
    tf = (ROOT / 'minikube-infrastructure/ubuntu-desktop-tool-cache.tf').read_text()
    assert 'count     = var.ubuntu_desktop != null ? 1 : 0' in tf
    assert 'kubernetes_namespace_v1.ubuntu_desktop[0].metadata[0].name' in tf
    assert 'node   = var.ubuntu_desktop.node' in tf and 'local.ubuntu_desktop_node_addresses' in tf
    assert 'local.chart_checksum["ubuntu-desktop-tool-cache"]' in tf
    assert '"ubuntu-desktop-tool-cache"' in (ROOT / 'minikube-infrastructure/_variables.tf').read_text()
    # Never an R2 key in Terraform: they are a Secret the workflow makes.
    assert 'R2' not in re.sub(r'#.*', '', tf)


def test_the_workflow_keeps_the_keys_out_of_logs_and_never_touches_the_old_cache():
    wf = yaml.safe_load(WORKFLOW.read_text())
    assert wf[True]['workflow_dispatch']['inputs']['action']['options'] == [
        'status', 'r2-secret', 'verify']
    assert wf['concurrency'] == {'group': 'ubuntu-desktop-tool-cache', 'cancel-in-progress': False}
    steps = wf['jobs']['manage']['steps']
    (secret,) = [s for s in steps if s.get('name') == 'R2 keys into Secret tool-cache-r2']
    assert '--from-file=LAB_TOOL_CACHE_R2_SECRET_ACCESS_KEY=<(printf' in secret['run']
    assert not re.search(r'echo[^\n]*\$LAB_TOOL_CACHE_R2_(ACCESS|SECRET)', secret['run'])
    ctl = (CHART / 'tool-cache-ctl.sh').read_text()
    # A fresh volume (the owner's choice): nothing reads, copies or deletes the old Lab cache in jithendar, and the
    # cache must not run on worker-3.
    assert 'jithendar' not in re.sub(r'#.*', '', ctl) and 'copy' not in wf[True]['workflow_dispatch']['inputs']['action']['options']
    assert 'node" != worker-3' in ctl
    assert 'tool-cache-ctl.sh' in (CHART / '.helmignore').read_text()


def test_the_desktop_installs_through_the_cache_with_the_internet_as_fallback():
    conf = dict(re.findall(r'^([A-Z_]+)=(\S+)', (TOOLS / 'tools.conf').read_text(), re.M))
    assert conf['TOOL_CACHE_URL'] == URL
    script = (TOOLS / 'install-tools.sh').read_text()
    # The settings first, so the package installs below already use the cache.
    assert script.index('part "Tool cache settings" tool_cache') < script.index('part "Ubuntu packages" packages')
    assert 'extra-index-url = https://pypi.org/simple/' in script
    # APT's mirror list: the cache, then the archive itself.
    assert '"$TOOL_CACHE_URL/apt/$m" "http://$m"' in script and 'mirror+file:/etc/apt/mirrors/tool-cache-' in script
    # A cache that does not answer leaves APT on Ubuntu's mirrors (APT retries a failing mirror for every file).
    apt = script.split('tc_apt() {', 1)[1].split('\n}\n', 1)[0]
    assert apt.index('tc_healthy ||') < apt.index('mirror+file:')
    assert 'npm_config_registry="$TOOL_CACHE_URL/npm/"' in script and '/healthz' in script
    assert 'direct {\\n    exclude = %s\\n  }' in script
    for registry in ('docker.io', 'ghcr.io', 'quay.io', 'gcr.io', 'registry.k8s.io'):
        assert registry in script


def launcher_ok():
    script = (TOOLS / 'install-tools.sh').read_text()
    code = re.search(r"<<'LAUNCHER'\n(#!/usr/bin/python3.*?)\nLAUNCHER\n", script, re.S).group(1)
    ns: dict = {}
    exec(compile(code.split('\ndef get(')[0].replace('args = sys.argv[1:]', 'args = []'), 'launcher', 'exec'), ns)
    return ns['ok']


@pytest.mark.parametrize('version, constraints, allowed', [
    ('3.2.4', ['~> 3.1'], True), ('4.0.0', ['~> 3.1'], False), ('3.1.9', ['~> 3.1.2'], True),
    ('3.2.0', ['~> 3.1.2'], False), ('1.5.0', ['>= 1.2', ' < 2.0'], True), ('2.0.0', ['>= 1.2', '< 2.0'], False),
    ('3.0.0', [], True), ('3.0.0', ['!= 3.0.0'], False), ('5.1.0', ['~> 5'], True), ('6.0.0', ['~> 5'], False),
    ('1.2.3', ['1.2.3'], True), ('1.2.4', ['= 1.2.3'], False),
])
def test_terraform_launcher_picks_versions_the_constraints_allow(version, constraints, allowed):
    assert launcher_ok()(version, constraints) is allowed
