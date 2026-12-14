"""DaemonSet binfmt (KAN-110): qemu arm64 emulation on every node, and Gatekeeper's exemption for it only."""
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]


def render(chart: str, *args: str) -> list[dict]:
    out = subprocess.check_output(['helm', 'template', 'x', str(ROOT / chart), '-n', 'binfmt', *args], text=True)
    return [d for d in yaml.safe_load_all(out) if d]


def test_only_the_installer_is_privileged_and_every_image_is_a_ghcr_digest():
    (ds,) = render('deploy/minikube/binfmt')
    spec = ds['spec']['template']['spec']
    (install,), (sleep,) = spec['initContainers'], spec['containers']
    assert install['securityContext'] == {'privileged': True} and install['args'] == ['--install', 'arm64']
    assert sleep['securityContext']['runAsNonRoot'] and sleep['securityContext']['capabilities'] == {'drop': ['ALL']}
    assert not spec.get('hostPID') and not spec.get('hostNetwork') and not spec.get('volumes')
    assert spec['tolerations'] == [{'operator': 'Exists'}] and spec['automountServiceAccountToken'] is False
    for c in (install, sleep):
        assert c['image'].startswith('ghcr.io/mrjithendar/') and '@sha256:' in c['image'], c['image']
        assert c['resources']['limits']['memory']


def test_gatekeeper_exempts_exactly_the_installer_image_in_namespace_binfmt():
    installer = yaml.safe_load((ROOT / 'deploy/minikube/binfmt/values.yaml').read_text())['installer']
    docs = {d['metadata']['name']: d for d in render('deploy/minikube/gatekeeper/constraints')}
    assert 'binfmt' in docs['disallow-privileged-containers']['spec']['match']['excludedNamespaces']
    own = docs['disallow-privileged-containers-binfmt']['spec']
    assert own['enforcementAction'] == 'deny' and own['match']['namespaces'] == ['binfmt']
    assert own['parameters'] == {'exemptImages': [installer]}


def test_without_an_exemption_there_is_one_privileged_constraint():
    docs = render('deploy/minikube/gatekeeper/constraints', '--set', 'privilegedContainers.exemption=null')
    names = [d['metadata']['name'] for d in docs if d['kind'] == 'K8sPSPPrivilegedContainer']
    assert names == ['disallow-privileged-containers']
    assert 'binfmt' not in docs[[d['metadata']['name'] for d in docs].index('disallow-privileged-containers')]['spec']['match']['excludedNamespaces']


def test_an_exempt_image_must_be_pinned_by_digest():
    r = subprocess.run(['helm', 'template', 'x', str(ROOT / 'deploy/minikube/gatekeeper/constraints'), '--set', 'privilegedContainers.exemption.images[0]=ghcr.io/x/y:1'], capture_output=True, text=True)
    assert r.returncode != 0 and 'pinned by digest' in r.stderr
