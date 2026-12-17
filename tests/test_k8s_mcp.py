"""The read-only Kubernetes MCP server at jithendar.com/k3s-mcp (deploy/minikube/k8s-mcp, docs/k8s-mcp.md): it can
only read, never Secrets or ConfigMaps, only the gateway may call it, and the gateway lets through only its own
Cloudflare Access application's token, failing closed without one."""
import json
from pathlib import Path
import re
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/k8s-mcp'
EDGE = ROOT / 'deploy/minikube/istio/edge'
EDGE_VALUES = yaml.safe_load((EDGE / 'values.yaml').read_text())
USERS = {login['name']: login['name'] + ':{SHA}' + 'A' * 27 + '=' for login in EDGE_VALUES['basicAuth']}
TEAM = 'team.cloudflareaccess.com'
ADMIN_AUD, MCP_AUD = 'a' * 64, 'b' * 64
ACCESS = ('--set', 'cloudflare.proxied=true', '--set', 'cloudflare.access.enabled=true',
          '--set', f'cloudflare.access.teamDomain={TEAM}', '--set', f'cloudflare.access.audiences[0]={ADMIN_AUD}')
WRITE_VERBS = {'create', 'update', 'patch', 'delete', 'deletecollection', 'impersonate', 'bind', 'escalate', '*'}


def helm(chart, *args, namespace):
    out = subprocess.check_output(['helm', 'template', chart.name, str(chart), '-n', namespace, *args], text=True,
                                  stderr=subprocess.PIPE)
    return [d for d in yaml.safe_load_all(out) if d]


def mcp():
    return helm(CHART, namespace='k8s-mcp')


def edge(*args):
    return helm(EDGE, '--set-json', 'basicAuthUsers=' + json.dumps(USERS), *args, namespace='istio-ingress')


def of(docs, kind, name, namespace=None):
    return next(d for d in docs if d['kind'] == kind and d['metadata']['name'] == name
                and (namespace is None or d['metadata'].get('namespace') == namespace))


def test_the_server_is_read_only_and_uses_its_own_service_account():
    config = of(mcp(), 'ConfigMap', 'k8s-mcp')['data']['config.toml']
    for line in ('read_only = true', 'disable_destructive = true', 'cluster_auth_mode = "kubeconfig"',
                 'require_oauth = false', 'toolsets = ["core"]'):
        assert line in config, line
    kinds = re.findall(r'kind = "(\w+)"', config)
    assert {'Secret', 'ConfigMap', 'Role', 'RoleBinding', 'ClusterRole', 'ClusterRoleBinding'} <= set(kinds)
    pod = of(mcp(), 'Deployment', 'k8s-mcp')['spec']['template']['spec']
    assert pod['serviceAccountName'] == 'k8s-mcp'
    assert ':latest' not in pod['containers'][0]['image']
    assert pod['containers'][0]['securityContext']['readOnlyRootFilesystem'] is True


def test_the_server_is_stateless_hides_tools_it_cannot_use_and_names_its_namespaces():
    import tomllib
    config = tomllib.loads(of(mcp(), 'ConfigMap', 'k8s-mcp')['data']['config.toml'])
    assert config['stateless'] is True
    # nodes/proxy is never granted, so the tools that need it are hidden rather than left to fail.
    assert {'nodes_log', 'nodes_stats_summary'} <= set(config['disabled_tools'])
    assert 'namespaces:' not in config['server_instructions']
    named = helm(CHART, '--set-json', 'readableNamespaces=["jithendar","rag"]', namespace='k8s-mcp')
    instructions = tomllib.loads(of(named, 'ConfigMap', 'k8s-mcp')['data']['config.toml'])['server_instructions']
    assert 'these namespaces: jithendar, rag.' in instructions and 'pods_list_in_namespace' in instructions
    container = of(mcp(), 'Deployment', 'k8s-mcp')['spec']['template']['spec']['containers'][0]
    for probe in ('readinessProbe', 'livenessProbe'):
        assert container[probe]['httpGet'] == {'path': '/healthz', 'port': 'http'}
    terraform = (ROOT / 'minikube-infrastructure/k8s-mcp.tf').read_text()
    assert 'yamlencode({ readableNamespaces = local.k8s_mcp_readable_namespaces })' in terraform
    assert 'for_each = toset(local.k8s_mcp_readable_namespaces)' in terraform


def test_rbac_only_reads_and_never_secrets_configmaps_exec_or_rbac():
    docs = mcp()
    roles = [d for d in docs if d['kind'] in ('ClusterRole', 'Role')]
    assert {r['metadata']['name'] for r in roles} == {'k8s-mcp-cluster-read', 'k8s-mcp-namespace-read'}
    for role in roles:
        for rule in role['rules']:
            assert set(rule['verbs']) <= {'get', 'list', 'watch'}, (role['metadata']['name'], rule)
            assert not set(rule['verbs']) & WRITE_VERBS
            for resource in rule['resources']:
                assert resource not in ('secrets', 'configmaps', '*'), resource
                assert resource.split('/')[-1] not in ('exec', 'attach', 'portforward', 'proxy'), resource
            assert 'rbac.authorization.k8s.io' not in rule['apiGroups'] and '*' not in rule['apiGroups']
    # Namespaced reads only through RoleBindings Terraform writes in each listed namespace, never cluster-wide.
    bindings = [d for d in docs if d['kind'] in ('ClusterRoleBinding', 'RoleBinding')]
    assert [(b['kind'], b['roleRef']['name']) for b in bindings] == [('ClusterRoleBinding', 'k8s-mcp-cluster-read')]
    terraform = (ROOT / 'minikube-infrastructure/k8s-mcp.tf').read_text()
    namespaces = re.findall(r'"([a-z0-9-]+)"', terraform.split('k8s_mcp_default_namespaces = [')[1].split(']')[0])
    assert 'kube-system' not in namespaces and 'k8s-mcp' not in namespaces and len(namespaces) == 10
    assert 'name      = "k8s-mcp-namespace-read"' in terraform


def test_only_the_gateway_may_call_the_server():
    docs = mcp()
    policy = of(docs, 'AuthorizationPolicy', 'k8s-mcp')['spec']
    assert policy['action'] == 'ALLOW'
    assert policy['rules'] == [{'from': [{'source': {'namespaces': ['istio-ingress']}}],
                                'to': [{'operation': {'ports': ['8080']}}]}]
    assert of(docs, 'PeerAuthentication', 'default')['spec'] == {'mtls': {'mode': 'STRICT'}}


def test_the_delegate_serves_only_the_prefix_and_drops_the_client_s_token():
    route = of(mcp(), 'VirtualService', 'k8s-mcp')['spec']
    assert 'hosts' not in route and 'gateways' not in route   # a delegate of the jithendar.com routing table
    (http,) = route['http']
    assert http['match'] == [{'uri': {'exact': '/k3s-mcp'}}, {'uri': {'exact': '/k3s-mcp/'}}]
    assert http['rewrite'] == {'uri': '/mcp'}
    assert http['headers']['request']['remove'] == ['authorization', 'cf-access-jwt-assertion', 'cookie']
    assert 'timeout' not in http


def test_the_root_routes_the_prefix_to_the_delegate():
    delegates = {d['prefix']: d['to'] for d in EDGE_VALUES['root']['delegates']}
    assert delegates['/k3s-mcp'] == 'k8s-mcp/k8s-mcp'
    assert '/k3s-mcp' not in EDGE_VALUES['cloudflare']['access']['prefixes']   # not the admin tools' application
    assert EDGE_VALUES['cloudflare']['access']['apps'] == [{'name': 'k8s-mcp', 'prefix': '/k3s-mcp'}]


def rules(docs):
    return of(docs, 'AuthorizationPolicy', 'cloudflare-access-apps')['spec']['rules']


def test_the_prefix_is_closed_until_its_access_application_is_set():
    for args in ((), ('--set', 'cloudflare.proxied=true'), ACCESS):
        policy = of(edge(*args), 'AuthorizationPolicy', 'cloudflare-access-apps')['spec']
        assert policy['action'] == 'DENY'
        (rule,) = policy['rules']
        assert rule['to'] == [{'operation': {'paths': ['/k3s-mcp', '/k3s-mcp/*']}}]
        assert 'from' not in rule and [w['key'] for w in rule['when']] == ['connection.sni', 'destination.port']


def test_only_the_mcp_application_s_token_opens_the_prefix():
    docs = edge(*ACCESS, '--set', f'cloudflare.access.appAudiences.k8s-mcp={MCP_AUD}')
    missing, other = rules(docs)
    assert missing['from'] == [{'source': {'notRequestPrincipals': [f'https://{TEAM}/*']}}]
    assert other['when'][0] == {'key': 'request.auth.audiences', 'notValues': [MCP_AUD]}
    for rule in (missing, other):
        assert rule['to'] == [{'operation': {'paths': ['/k3s-mcp', '/k3s-mcp/*']}}]
    # The gateway accepts the MCP application's tokens as well as the admin tools'.
    jwt = of(docs, 'RequestAuthentication', 'cloudflare-access')['spec']['jwtRules'][0]
    assert jwt['audiences'] == [ADMIN_AUD, MCP_AUD]


def test_the_mcp_application_s_token_never_opens_the_admin_tools():
    admin = of(edge(*ACCESS, '--set', f'cloudflare.access.appAudiences.k8s-mcp={MCP_AUD}'),
               'AuthorizationPolicy', 'cloudflare-access')['spec']
    assert admin['action'] == 'DENY'
    no_token, mcp_token = admin['rules']
    assert no_token['to'] == mcp_token['to'] and '/argocd' in mcp_token['to'][0]['operation']['paths']
    assert mcp_token['when'][0] == {'key': 'request.auth.audiences', 'values': [MCP_AUD]}
    # Without an MCP application, the admin policy is as before.
    assert len(of(edge(*ACCESS), 'AuthorizationPolicy', 'cloudflare-access')['spec']['rules']) == 1


def test_terraform_installs_it_only_with_cloudflare_access():
    text = (ROOT / 'minikube-infrastructure/k8s-mcp.tf').read_text()
    # The namespace list read from the cluster, the namespace and the release: none while var.k8s_mcp is unset.
    assert text.count('count = var.k8s_mcp == null ? 0 : 1') == 3
    assert 'var.cloudflare_access != null && var.cloudflare_proxied' in text
    assert '"k8s-mcp"' in (ROOT / 'minikube-infrastructure/_variables.tf').read_text().split('local_charts')[1].split(']')[0]
    assert '{ "k8s-mcp" = var.k8s_mcp.access_audience }' in (ROOT / 'minikube-infrastructure/istio.tf').read_text()
