"""The Ubuntu desktop on worker-4 (deploy/minikube/ubuntu-desktop, docs/contabo-worker-4-desktop.md): one pod on the
GUI node, RDP only from the allow-list with the client's own address, least privilege, and no render without the
owner's numbers or a pinned image."""
from pathlib import Path
import hashlib
import re
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/ubuntu-desktop'
FIXTURE = ROOT / 'tests/fixtures/ubuntu-desktop-values.yaml'
BASELINE_CAPABILITIES = {'AUDIT_WRITE', 'CHOWN', 'DAC_OVERRIDE', 'FOWNER', 'FSETID', 'KILL', 'MKNOD', 'NET_BIND_SERVICE',
                         'SETFCAP', 'SETGID', 'SETPCAP', 'SETUID', 'SYS_CHROOT'}


def helm(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(['helm', 'template', 'ubuntu-desktop', str(CHART), '-n', 'ubuntu-desktop', *args],
                          capture_output=True, text=True)


def render(*args: str) -> dict[str, dict]:
    r = helm('-f', str(FIXTURE), *args)
    assert r.returncode == 0, r.stderr
    return {d['kind']: d for d in yaml.safe_load_all(r.stdout) if d}


def test_one_desktop_on_the_gui_node_with_its_own_volume_and_priority():
    docs = render()
    assert set(docs) == {'StatefulSet', 'Service', 'NetworkPolicy', 'PriorityClass'}
    sts = docs['StatefulSet']['spec']
    pod = sts['template']['spec']
    assert sts['replicas'] == 1
    assert pod['nodeSelector'] == {'moks.io/gui': 'true'}
    assert pod['priorityClassName'] == docs['PriorityClass']['metadata']['name'] == 'ubuntu-desktop'
    assert docs['PriorityClass']['value'] == 100 and docs['PriorityClass']['globalDefault'] is False
    (claim,) = sts['volumeClaimTemplates']
    assert claim['spec']['storageClassName'] == 'local-path'
    assert claim['spec']['resources']['requests']['storage'] == '50Gi'
    (c,) = pod['containers']
    assert {m['mountPath'] for m in c['volumeMounts'] if m['name'] == 'data'} == {'/home', '/var/lib/desktop'}
    for probe in ('livenessProbe', 'readinessProbe', 'startupProbe'):
        assert c[probe]['tcpSocket']['port'] == 'rdp', probe
    assert c['ports'] == [{'name': 'rdp', 'containerPort': 3389, 'protocol': 'TCP'}]
    assert c['resources'] == {'requests': {'cpu': '1', 'memory': '1Gi'}, 'limits': {'cpu': '2', 'memory': '2Gi'}}


def test_least_privilege():
    pod = render()['StatefulSet']['spec']['template']['spec']
    (c,) = pod['containers']
    sc = c['securityContext']
    assert sc['privileged'] is False and sc['allowPrivilegeEscalation'] is False
    assert sc['capabilities']['drop'] == ['ALL'] and set(sc['capabilities']['add']) <= BASELINE_CAPABILITIES
    assert pod['securityContext']['seccompProfile'] == {'type': 'RuntimeDefault'}
    assert pod['automountServiceAccountToken'] is False
    assert not any(pod.get(k) for k in ('hostNetwork', 'hostPID', 'hostIPC'))
    assert not any('hostPath' in v for v in pod['volumes'])
    password = next(v for v in pod['volumes'] if v['name'] == 'password')
    assert password['secret']['secretName'] == 'ubuntu-desktop-password'
    assert not any('password' in (e.get('name', '') + str(e.get('value', ''))).lower() for e in c.get('env', []))


def test_image_is_ghcr_pinned_by_digest_and_its_tag_is_the_hash_of_image_dir():
    (c,) = render()['StatefulSet']['spec']['template']['spec']['containers']
    assert re.fullmatch(r'ghcr\.io/mrjithendar/ubuntu-desktop:noble-[0-9a-f]{12}@sha256:[0-9a-f]{64}', c['image']), c['image']
    # The same hash the build workflow computes: sha256sum of every file in image/, sorted by path, then of that list.
    files = sorted(p.relative_to(CHART).as_posix() for p in (CHART / 'image').rglob('*') if p.is_file())
    listing = ''.join(f'{hashlib.sha256((CHART / f).read_bytes()).hexdigest()}  {f}\n' for f in files)
    want = 'noble-' + hashlib.sha256(listing.encode()).hexdigest()[:12]
    assert yaml.safe_load((CHART / 'values.yaml').read_text())['image']['tag'] == want
    dockerfile = (CHART / 'image/Dockerfile').read_text()
    assert re.search(r'^FROM --platform=linux/amd64 ghcr\.io/\S+@sha256:[0-9a-f]{64}$', dockerfile, re.M)


def test_rdp_only_from_the_allow_list_with_the_clients_own_address():
    docs = render()
    svc = docs['Service']['spec']
    assert svc['type'] == 'NodePort' and svc['externalTrafficPolicy'] == 'Local'
    assert [(p['port'], p['nodePort']) for p in svc['ports']] == [(3389, 31389)]
    np = docs['NetworkPolicy']['spec']
    assert set(np['policyTypes']) == {'Ingress', 'Egress'}
    (rule,) = np['ingress']
    assert [f['ipBlock']['cidr'] for f in rule['from']] == ['192.0.2.10/32', '198.51.100.0/24']
    assert rule['ports'] == [{'port': 3389, 'protocol': 'TCP'}]
    internet = next(r for r in np['egress'] if 'ipBlock' in r['to'][0])
    assert '10.0.0.0/8' in internet['to'][0]['ipBlock']['except']


def test_an_empty_allow_list_has_no_service_and_admits_nobody():
    docs = render('--set-json', 'rdp.allowedCidrs=[]')
    assert 'Service' not in docs
    assert docs['NetworkPolicy']['spec']['ingress'] == []


def test_tls_only_xrdp():
    dockerfile = (CHART / 'image/Dockerfile').read_text()
    assert "'s|^security_layer=.*|security_layer=tls|'" in dockerfile
    assert "ssl_protocols=TLSv1.2, TLSv1.3" in dockerfile and 'AllowRootLogin=false' in dockerfile


def test_refuses_to_render_without_the_owners_numbers_or_a_digest():
    for args, words in (
        (['--set', 'image.digest='], 'image.digest'),
        (['--set', 'resources=null'], 'resources.requests.cpu'),
        (['--set', 'resources.limits.memory=null'], 'resources.limits.memory'),
        (['--set', 'priorityClass.value=null'], 'priorityClass.value'),
        (['--set-json', 'rdp.allowedCidrs=["10.0.0.0/8"]'], '/16 or narrower'),
    ):
        r = helm('-f', str(FIXTURE), *args)
        assert r.returncode != 0 and words in r.stderr, (args, r.stderr)
    r = helm()
    assert r.returncode != 0 and 'image.digest' in r.stderr
