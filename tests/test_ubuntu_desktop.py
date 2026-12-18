"""The Ubuntu desktop on worker-4 (deploy/minikube/ubuntu-desktop, docs/contabo-worker-4-desktop.md): one pod on the
GUI node, RDP only from the allow-list with the client's own address, least privilege, a volume that outlives the pod,
and no render without the owner's numbers, the node or a pinned image."""
from pathlib import Path
import hashlib
import re
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/ubuntu-desktop'
TOOLS = ROOT / 'deploy/minikube/ubuntu-desktop-tools'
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
    assert set(docs) == {'StatefulSet', 'Service', 'NetworkPolicy', 'PriorityClass', 'Gateway', 'VirtualService',
                         'EnvoyFilter', 'AuthorizationPolicy'}
    sts = docs['StatefulSet']['spec']
    pod = sts['template']['spec']
    # No replicas: a stop (scale to 0) survives the next Terraform apply.
    assert 'replicas' not in sts
    assert pod['nodeSelector'] == {'moks.io/gui': 'true', 'kubernetes.io/hostname': 'worker-4'}
    assert pod['priorityClassName'] == docs['PriorityClass']['metadata']['name'] == 'ubuntu-desktop'
    assert docs['PriorityClass']['value'] == 100 and docs['PriorityClass']['globalDefault'] is False
    # It waits for room; it never evicts another pod to start.
    assert docs['PriorityClass']['preemptionPolicy'] == 'Never'
    assert sts['persistentVolumeClaimRetentionPolicy'] == {'whenDeleted': 'Retain', 'whenScaled': 'Retain'}
    (claim,) = sts['volumeClaimTemplates']
    assert claim['spec']['storageClassName'] == 'local-path'
    assert claim['spec']['resources']['requests']['storage'] == '50Gi'
    (c,) = pod['containers']
    assert {m['mountPath'] for m in c['volumeMounts'] if m['name'] == 'data'} == {'/home', '/var/lib/desktop'}
    for probe in ('livenessProbe', 'readinessProbe', 'startupProbe'):
        assert c[probe]['tcpSocket']['port'] == 'rdp', probe
    assert c['ports'] == [{'name': 'rdp', 'containerPort': 3389, 'protocol': 'TCP'}]
    assert c['resources'] == {'requests': {'cpu': '1', 'memory': '1Gi'}, 'limits': {'cpu': '2', 'memory': '2Gi'}}
    assert {e['name']: e['value'] for e in c['env']} == {'DESKTOP_USER': 'desktop', 'DESKTOP_CLIPBOARD': 'true',
                                                         'DESKTOP_CLAUDE_CODE': 'true', 'DESKTOP_REMOTE_CONTROL': 'true'}
    (c,) = render('--set', 'rdp.clipboard=false')['StatefulSet']['spec']['template']['spec']['containers']
    assert {e['name']: e['value'] for e in c['env']}['DESKTOP_CLIPBOARD'] == 'false'
    (c,) = render('--set', 'claudeCode.install=false')['StatefulSet']['spec']['template']['spec']['containers']
    assert {e['name']: e['value'] for e in c['env']}['DESKTOP_CLAUDE_CODE'] == 'false'
    (c,) = render('--set', 'claudeCode.remoteControl=false')['StatefulSet']['spec']['template']['spec']['containers']
    assert {e['name']: e['value'] for e in c['env']}['DESKTOP_REMOTE_CONTROL'] == 'false'


def test_the_local_path_class_keeps_volumes():
    # Values of the provisioner chart (minikube-infrastructure/local-path.tf); k3s's own local-storage, whose class
    # deletes volumes, is disabled on Contabo.
    cls = yaml.safe_load((ROOT / 'deploy/minikube/storage/local-path.yaml').read_text())['storageClass']
    assert cls['name'] == 'local-path' and cls['create'] is True
    assert cls['reclaimPolicy'] == 'Retain' and cls['volumeBindingMode'] == 'WaitForFirstConsumer'
    assert '"--disable=local-storage",' in (ROOT / 'contabo-k3s/terraform/inventory.tf').read_text()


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
    assert re.search(r'^FROM --platform=linux/amd64 ghcr\.io/\S+@sha256:[0-9a-f]{64}( AS \S+)?$', dockerfile, re.M)
    # Every stage comes from ghcr.io, pinned by digest.
    froms = re.findall(r'^FROM (?:--platform=\S+ )?(\S+)', dockerfile, re.M)
    assert froms and all(f == 'desktop' or re.fullmatch(r'ghcr\.io/\S+@sha256:[0-9a-f]{64}', f) for f in froms), froms


def test_rdp_only_from_the_allow_list_with_the_clients_own_address():
    docs = render()
    # Inside the cluster only: rdp.<domain>:3389 comes in through HAProxy and the Istio gateway, never a NodePort.
    svc = docs['Service']['spec']
    assert svc['type'] == 'ClusterIP' and 'externalTrafficPolicy' not in svc
    assert svc['ipFamilyPolicy'] == 'SingleStack' and svc['ipFamilies'] == ['IPv4']
    assert [(p['name'], p['port'], p.get('nodePort')) for p in svc['ports']] == [('tcp-rdp', 3389, None)]
    gateway_pods = {'istio': 'ingressgateway'}
    gw = docs['Gateway']
    assert gw['metadata']['namespace'] == 'istio-ingress' and gw['spec']['selector'] == gateway_pods
    assert gw['spec']['servers'] == [{'port': {'number': 3389, 'name': 'tcp-rdp', 'protocol': 'TCP'}, 'hosts': ['*']}]
    vs = docs['VirtualService']['spec']
    assert vs['gateways'] == [gw['metadata']['name']] and vs['exportTo'] == ['.']
    (route,) = vs['tcp']
    assert route['match'] == [{'port': 3389}]
    assert route['route'] == [{'destination': {'host': 'ubuntu-desktop.ubuntu-desktop.svc.cluster.local',
                                               'port': {'number': 3389}}}]
    # The client's own address, from HAProxy's PROXY protocol header, which every connection must carry.
    (patch,) = docs['EnvoyFilter']['spec']['configPatches']
    assert patch['match']['listener']['portNumber'] == 3389 and patch['patch']['operation'] == 'INSERT_FIRST'
    assert patch['patch']['value']['typed_config']['allow_requests_without_proxy_protocol'] is False
    ap = docs['AuthorizationPolicy']
    assert ap['metadata']['namespace'] == 'istio-ingress' and ap['spec']['selector']['matchLabels'] == gateway_pods
    assert ap['spec']['action'] == 'DENY'
    (rule,) = ap['spec']['rules']
    assert rule['to'] == [{'operation': {'ports': ['3389']}}]
    assert rule['from'] == [{'source': {'notRemoteIpBlocks': ['192.0.2.10/32', '198.51.100.0/24']}}]
    np = docs['NetworkPolicy']['spec']
    assert set(np['policyTypes']) == {'Ingress', 'Egress'}
    (rule,) = np['ingress']
    assert rule['from'] == [{'namespaceSelector': {'matchLabels': {'kubernetes.io/metadata.name': 'istio-ingress'}},
                             'podSelector': {'matchLabels': gateway_pods}}]
    assert rule['ports'] == [{'port': 3389, 'protocol': 'TCP'}]
    internet = next(r for r in np['egress'] if 'ipBlock' in r['to'][0])
    assert '10.0.0.0/8' in internet['to'][0]['ipBlock']['except']


def test_the_desktop_cannot_reach_the_nodes_public_addresses():
    # ufw lets pod traffic in on every node address, so the public ones are denied as the private ranges are.
    def internet(*args: str) -> dict:
        np = render(*args)['NetworkPolicy']['spec']
        return next(r for r in np['egress'] if 'ipBlock' in r['to'][0])['to'][0]['ipBlock']
    assert internet()['except'] == ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16', '100.64.0.0/10']
    block = internet('--set-json', 'egress.nodeAddresses=["203.0.113.4/32","203.0.113.9/32"]')
    assert block['cidr'] == '0.0.0.0/0'
    assert block['except'][-2:] == ['203.0.113.4/32', '203.0.113.9/32'] and '10.0.0.0/8' in block['except']
    tf = (ROOT / 'minikube-infrastructure/ubuntu-desktop.tf').read_text()
    assert 'data "kubernetes_nodes" "ubuntu_desktop"' in tf and 'entry.type == "ExternalIP"' in tf
    assert 'egress = { nodeAddresses = local.ubuntu_desktop_node_addresses }' in tf


def test_the_gateway_and_the_edge_carry_rdp_on_3389():
    gateway = yaml.safe_load((ROOT / 'deploy/minikube/istio/ingressgateway-nodeport.yaml').read_text())['service']
    base = yaml.safe_load((ROOT / 'deploy/minikube/istio/ingressgateway.yaml').read_text())['service']['ports']
    # Helm replaces the list: 15021/80/443 must stay exactly as ingressgateway.yaml has them.
    assert gateway['ports'][:-1] == base
    assert gateway['ports'][-1] == {'name': 'tcp-rdp', 'port': 3389, 'protocol': 'TCP', 'targetPort': 3389,
                                    'nodePort': 31390}
    haproxy = (ROOT / 'contabo-k3s/ansible/templates/edge-haproxy.cfg.j2').read_text()
    assert '(3389, 31390)' in haproxy
    dns = (ROOT / 'contabo-k3s/terraform/cloudflare.tf').read_text()
    rdp = dns[dns.index('resource "cloudflare_dns_record" "rdp"'):]
    assert 'proxied = false' in rdp[:rdp.index('}')]


def test_an_empty_allow_list_has_no_service_and_admits_nobody():
    docs = render('--set-json', 'rdp.allowedCidrs=[]')
    assert not {'Service', 'Gateway', 'VirtualService', 'EnvoyFilter', 'AuthorizationPolicy'} & set(docs)
    assert docs['NetworkPolicy']['spec']['ingress'] == []


def test_tls_only_xrdp():
    dockerfile = (CHART / 'image/Dockerfile').read_text()
    assert "'s|^security_layer=.*|security_layer=tls|'" in dockerfile
    assert "ssl_protocols=TLSv1.2, TLSv1.3" in dockerfile and 'AllowRootLogin=false' in dockerfile
    # A disconnect keeps the session; the next login of the same user gets it back.
    assert 'KillDisconnected=false' in dockerfile and 'Policy=UB' in dockerfile


def test_image_pins_and_checks_what_it_downloads():
    dockerfile = (CHART / 'image/Dockerfile').read_text()
    for image in re.findall(r'^FROM (?:--platform=\S+ )?(\S+)', dockerfile, re.M):
        assert image == 'desktop' or re.fullmatch(r'ghcr\.io/\S+@sha256:[0-9a-f]{64}', image), image
    # Each downloaded tool is checked with sha256sum before it is used (kubectl, Terraform and Node against pinned sums).
    for tool in ('kubectl', 'terraform.zip', 'helm.tgz', 'node.tar.xz'):
        assert re.search(rf'  {re.escape(tool)}" \| sha256sum -c -', dockerfile), tool
    for pinned in ('KUBECTL_SHA256', 'TERRAFORM_SHA256', 'NODE_SHA256'):
        assert re.search(rf'^ARG {pinned}=[0-9a-f]{{64}}$', dockerfile, re.M), pinned
    # Signed apt repositories, by fingerprint; no sudo; no sandbox switched off; no secret baked in.
    assert 'BC528686B50D79E339D3721CEB3E94ADBE1229CF' in dockerfile
    assert '! command -v sudo' in dockerfile
    assert '--no-sandbox' not in dockerfile and 'ANTHROPIC_API_KEY' not in dockerfile
    # Claude Code is not in the image: it lives in the user's home, where it updates itself (desktop-start).
    assert 'npm install -g' not in dockerfile and 'DISABLE_AUTOUPDATER=1' not in dockerfile
    assert 'DISABLE_AUTOUPDATER' not in (CHART / 'image/startwm.sh').read_text()


def test_claude_code_is_installed_in_the_home_by_the_user_never_as_root_and_never_blocks_the_desktop():
    start = (CHART / 'image/desktop-start').read_text()
    # Anthropic's documented Linux install command, run as the desktop user with a clean environment (no key or token).
    assert "runuser -u \"$user\" -- env -i HOME=\"$home\"" in start
    assert "curl -fsSL https://claude.ai/install.sh | bash" in start
    assert 'ANTHROPIC_API_KEY' not in start and 'CLAUDE_CODE_OAUTH_TOKEN' not in start
    # Only when it is missing, in the background, and only xrdp's two processes end the container.
    assert 'if [[ -x "$home/.local/bin/claude" ]]' in start and 'install_claude_code &' in start
    assert 'wait -n "$sesman" "$xrdp"' in start


def test_remote_control_runs_as_the_user_waits_for_a_sign_in_and_never_stops_the_desktop():
    start = (CHART / 'image/desktop-start').read_text()
    rc = (CHART / 'image/desktop-remote-control').read_text()
    dockerfile = (CHART / 'image/Dockerfile').read_text()
    assert 'COPY desktop-start desktop-remote-control /usr/local/bin/' in dockerfile
    # Started as the user with a clean environment, in the background; switched off by DESKTOP_REMOTE_CONTROL=false.
    assert 'runuser -u "$user" -- env -i HOME="$home"' in start
    assert '/usr/local/bin/desktop-remote-control &' in start and 'case "${DESKTOP_REMOTE_CONTROL:-true}" in' in start
    assert 'wait -n "$sesman" "$xrdp"' in start and 'kill -TERM "$remote_control"' in start
    # Never signs in or carries a key: it waits for the user's own sign-in, and starts nothing while signed out.
    assert 'auth status' in rc and 'auth login' not in rc and '/login' in rc
    for secret in ('ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN', 'setup-token'):
        assert secret not in rc and secret not in start, secret
    # One Remote Control at a time, in ~/workspace, in a terminal (tmux), with a growing wait when it keeps ending.
    assert 'workdir="$HOME/workspace"' in rc and 'session=remote-control' in rc
    assert 'remote_control_running' in rc and 'max_wait=900' in rc
    assert '"sleep 1; exec \\"$claude\\" remote-control"' in rc


def test_first_start_never_overwrites_the_users_files():
    start = (CHART / 'image/desktop-start').read_text()
    # Only a home that does not exist yet is made from /etc/skel (and given to the user as a whole); an existing one
    # keeps every file as it is.
    assert start.count('chown -R') == 1 and 'cp -rT /etc/skel "$home"\n  chown -R' in start
    assert 'if [[ ! -d "$home" ]]' in start and 'rm -rf' not in start
    # Shortcuts are copied once, never over a file of the same name; missing folders are made, never replaced.
    assert 'shortcuts_version=1' in start and '[[ -e "$home/$dir" ]] ||' in start


def test_the_rdp_allow_list_is_not_in_the_repository():
    assert not (ROOT / 'contabo-k3s/rdp-allowed-ips.txt').exists()
    variables = (ROOT / 'minikube-infrastructure/_variables.tf').read_text()
    block = variables[variables.index('variable "ubuntu_desktop_rdp_allowed_cidrs"'):]
    assert re.search(r'^\s+sensitive\s+= true$', block[:block.index('\n}')], re.M)
    create = (ROOT / '.github/workflows/create-contabo-k3s.yml').read_text()
    # The secret, or else ADMIN_CIDRS, reaches Terraform through GITHUB_ENV, each entry masked in the public logs.
    assert 'RDP_ALLOWED_CIDRS: ${{ secrets.UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS }}' in create
    assert 'TF_VAR_ubuntu_desktop_rdp_allowed_cidrs:' not in create
    assert 'python3 -I contabo-k3s/allow-list.py rdp-access "$RDP_ALLOWED_CIDRS" "$cidrs"' in create
    assert create.index('::add-mask::$entry') < create.index('echo "TF_VAR_ubuntu_desktop_rdp_allowed_cidrs=$rdp"')


def test_the_owners_numbers():
    tfvars = (ROOT / 'minikube-infrastructure/vars/contabo-k3s.tfvars').read_text()
    block = tfvars[tfvars.index('ubuntu_desktop = {') + len('ubuntu_desktop = {'):]
    block = block[:block.index('}')]
    got = dict(re.findall(r'(\w+)\s*=\s*"?([^"\n]+)"?', block))
    assert got == {'cpu_request': '500m', 'memory_request': '1Gi', 'cpu_limit': '2000m', 'memory_limit': '4Gi',
                   'priority': '0', 'shm_size': '512Mi', 'node': 'worker-4'}


def test_management_workflow_and_the_check_after_apply():
    wf = yaml.safe_load((ROOT / '.github/workflows/ubuntu-desktop-management.yml').read_text())
    inputs = wf[True]['workflow_dispatch']['inputs']
    assert inputs['action']['options'] == ['status', 'health-check', 'verify', 'start', 'stop', 'restart',
                                           'set-password', 'rotate-password', 'install-tools', 'tools-status']
    steps = wf['jobs']['manage']['steps']
    confirm = next(s for s in steps if s.get('name') == 'Confirmation')
    assert 'stop|restart|rotate-password)' in confirm['run'] and '"$CONFIRM" == yes' in confirm['run']
    assert not (ROOT / '.github/workflows/ubuntu-desktop-password.yml').exists()
    create = yaml.safe_load((ROOT / '.github/workflows/create-contabo-k3s.yml').read_text())
    for job in create['jobs'].values():
        names = [s.get('name') for s in job.get('steps', [])]
        if 'Ubuntu desktop' in names:
            step = job['steps'][names.index('Ubuntu desktop')]
            assert 'desktop-ctl.sh verify' in step['run'] and 'apply' in step['if']
            break
    else:
        raise AssertionError('create-contabo-k3s.yml does not check the desktop after an apply')
    ctl = (CHART / 'desktop-ctl.sh').read_text()
    for action in ('status', 'health-check', 'verify', 'start', 'stop', 'restart'):
        assert re.search(rf'^\s+{re.escape(action)}\)', ctl, re.M), action


def test_build_workflow_tests_scans_and_pins_from_ghcr():
    wf = yaml.safe_load((ROOT / '.github/workflows/build-ubuntu-desktop-image.yml').read_text())
    assert re.fullmatch(r'ghcr\.io/aquasecurity/trivy:[0-9.]+@sha256:[0-9a-f]{64}', wf['env']['TRIVY_IMAGE'])
    runs = '\n'.join(s.get('run', '') for s in wf['jobs']['build']['steps'])
    assert 'tests/image-test.sh' in runs and 'cyclonedx' in runs and '--exit-code 1' in runs
    pin = wf['jobs']['pin']
    assert pin['permissions'] == {'contents': 'write', 'pull-requests': 'write'}
    assert "github.event_name == 'push'" in pin['if']
    assert wf['permissions'] == {'contents': 'read'}


def test_refuses_to_render_without_the_owners_numbers_or_a_digest():
    for args, words in (
        (['--set', 'image.digest='], 'image.digest'),
        (['--set', 'resources=null'], 'resources.requests.cpu'),
        (['--set', 'resources.limits.memory=null'], 'resources.limits.memory'),
        (['--set', 'priorityClass.value=null'], 'priorityClass.value'),
        (['--set-json', 'rdp.allowedCidrs=["10.0.0.0/8"]'], '/16 or narrower'),
        (['--set', 'node='], 'node is not set'),
        (['--set', 'rdp.clipboard=maybe'], 'rdp.clipboard'),
        (['--set', 'rdp.disabled=maybe'], 'rdp.disabled must be true or false'),
        (['--set', 'rdp.disabled=true'], 'rdp.disabled is true but rdp.allowedCidrs has entries'),
        (['--set', 'claudeCode.install=maybe'], 'claudeCode.install'),
        (['--set', 'claudeCode.remoteControl=maybe'], 'claudeCode.remoteControl'),
        (['--set', 'tools.reinstallAtStart=maybe'], 'tools.reinstallAtStart'),
        (['--set-json', 'egress.nodeAddresses=["203.0.113.0/24"]'], 'egress.nodeAddresses'),
    ):
        r = helm('-f', str(FIXTURE), *args)
        assert r.returncode != 0 and words in r.stderr, (args, r.stderr)
    # The chart's own values never carry the owner's numbers. Their digest is empty between an image change and its
    # digest pull request, so a placeholder stands in for it here.
    r = helm('--set', 'image.digest=sha256:' + '0' * 64)
    assert r.returncode != 0 and 'resources.requests.cpu' in r.stderr


def test_tools_install_by_workflow_and_again_at_every_pod_start():
    container = render()['StatefulSet']['spec']['template']['spec']['containers'][0]
    command = container['lifecycle']['postStart']['exec']['command']
    assert command[:2] == ['/bin/sh', '-c']
    hook = command[2]
    # In the background, and the hook itself never fails the container.
    assert 'setsid' in hook and hook.rstrip().endswith('exit 0') and 'install-tools.sh --at-start' in hook
    # Runs only a copy that root owns and nobody else can change: the user's home is on the same volume.
    assert '! -L "$1"' in hook and 'stat -c %u "$1")" = 0' in hook and '-perm /022' in hook
    for path in ('/var/lib/desktop', '"$d"', '"$d/install-tools.sh"', '"$d/tools.conf"', '"$d/aws-cli.asc"'):
        assert f'safe {path}' in hook, path
    off = render('--set', 'tools.reinstallAtStart=false')['StatefulSet']['spec']['template']['spec']['containers'][0]
    assert 'lifecycle' not in off
    # Outside the chart: a change to the tools never changes the chart's checksum, so never restarts the pod.
    assert TOOLS.is_dir() and not list(CHART.rglob('install-tools.sh'))
    ctl = (CHART / 'desktop-ctl.sh').read_text()
    for action in ('install-tools', 'tools-status'):
        assert re.search(rf'^\s+{re.escape(action)}\)', ctl, re.M), action
    assert '../ubuntu-desktop-tools' in ctl and 'install -d -o root -g root -m 0711 $tools_dir' in ctl
    assert 'chown root:root /var/lib/desktop; chmod 0755 /var/lib/desktop' in ctl
    wf = yaml.safe_load((ROOT / '.github/workflows/ubuntu-desktop-management.yml').read_text())
    assert 'extra_packages' in wf[True]['workflow_dispatch']['inputs']
    step = next(s for s in wf['jobs']['manage']['steps'] if s.get('name') == 'Desktop ${{ inputs.action }}')
    assert step['env']['EXTRA_PACKAGES'] == '${{ inputs.extra_packages }}'


def test_tool_downloads_are_checked_before_use():
    script = (TOOLS / 'install-tools.sh').read_text()
    # Google's signing key (google.com/linuxrepositories) and the AWS CLI team's key (AWS CLI install guide).
    assert 'GOOGLE_KEY_FINGERPRINT=EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796' in script
    assert 'AWS_KEY_FINGERPRINT=FB5DB77FD5C118B80511ADA8A6310ACC4672475C' in script
    assert 'signed-by=/etc/apt/keyrings/google-chrome.gpg' in script and 'repo_add_once="false"' in script
    assert 'VALIDSIG' in script and 'sha256sum' in script
    asc = (TOOLS / 'aws-cli.asc').read_text()
    assert asc.startswith('-----BEGIN PGP PUBLIC KEY BLOCK-----') and 'PRIVATE' not in asc
    conf = dict(re.findall(r'^([A-Z_]+)=(\S+)', (TOOLS / 'tools.conf').read_text(), re.M))
    assert conf['CHROME'] == 'true'
    # istioctl matches the mesh it talks to.
    chart = yaml.safe_load((ROOT / 'deploy/minikube/istio/charts/gateway/Chart.yaml').read_text())
    assert conf['ISTIOCTL_VERSION'] == chart['appVersion']
    packages = re.search(r'UBUNTU_PACKAGES=\((.*?)\)', (TOOLS / 'tools.conf').read_text(), re.S).group(1)
    names = re.sub(r'#.*', '', packages).split()
    assert names and all(re.fullmatch(r'[a-z0-9][a-z0-9+.-]+', n) for n in names), names
