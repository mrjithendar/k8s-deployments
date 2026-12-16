"""Alertmanager in the Prometheus chart: Prometheus sends alerts to it, it posts them to the site's webhook with a
token read from a Secret (never inline), info alerts stay in Prometheus, and `alertmanager.enabled: false` removes it all."""
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/observability/prometheus'
ALERTS = yaml.safe_load((CHART / 'files/alerts.yml').read_text())


def render(*extra):
    out = subprocess.check_output(['helm', 'template', 'prometheus', str(CHART), '-n', 'monitoring', *extra], text=True)
    return [d for d in yaml.safe_load_all(out) if d]


def find(docs, kind, name):
    return next((d for d in docs if d['kind'] == kind and d['metadata']['name'] == name), None)


def prometheus_config(docs):
    cm = next(d for d in docs if d['kind'] == 'ConfigMap' and 'prometheus.yml' in d.get('data', {}))
    return yaml.safe_load(cm['data']['prometheus.yml'])


def test_prometheus_sends_alerts_to_alertmanager_and_scrapes_it():
    config = prometheus_config(render())
    target = 'alertmanager.monitoring.svc.cluster.local:9093'
    assert config['alerting']['alertmanagers'] == [{'static_configs': [{'targets': [target]}]}]
    job = next(j for j in config['scrape_configs'] if j['job_name'] == 'alertmanager')
    assert job['static_configs'] == [{'targets': [target]}]


def test_alertmanager_posts_to_the_site_with_a_token_from_a_secret():
    docs = render()
    config = yaml.safe_load(find(docs, 'ConfigMap', 'alertmanager-config')['data']['alertmanager.yml'])
    site = next(r for r in config['receivers'] if r['name'] == 'site')
    hook = site['webhook_configs'][0]
    assert hook['url'] == 'http://jithendar-com.jithendar.svc.cluster.local/api/alerts/alertmanager'
    assert hook['send_resolved'] is True and hook['max_alerts'] > 0
    assert hook['http_config']['authorization'] == {'type': 'Bearer', 'credentials_file': '/etc/alertmanager/webhook/token'}
    assert 'credentials' not in hook['http_config']['authorization']
    # info stays in Prometheus; everything else reaches the site.
    assert config['route']['receiver'] == 'site'
    assert {'matchers': ['severity="info"'], 'receiver': 'discard'} in config['route']['routes']
    assert next(r for r in config['receivers'] if r['name'] == 'discard') == {'name': 'discard'}

    deploy = find(docs, 'Deployment', 'alertmanager')
    spec = deploy['spec']['template']['spec']
    secret = next(v for v in spec['volumes'] if v['name'] == 'webhook')['secret']
    assert secret == {'secretName': 'alertmanager-webhook', 'optional': True}
    container = spec['containers'][0]
    assert container['image'].startswith('prom/alertmanager:v')
    assert '--cluster.listen-address=' in container['args']
    assert container['securityContext']['readOnlyRootFilesystem'] is True
    assert deploy['spec']['replicas'] == 1
    assert deploy['spec']['template']['metadata']['labels']['app'] == 'alertmanager'
    assert 'checksum/config' in deploy['spec']['template']['metadata']['annotations']
    assert find(docs, 'Service', 'alertmanager')['spec']['ports'][0]['port'] == 9093


def test_disabling_alertmanager_removes_it_and_the_alerting_block():
    docs = render('--set', 'alertmanager.enabled=false')
    assert find(docs, 'Deployment', 'alertmanager') is None
    assert find(docs, 'ConfigMap', 'alertmanager-config') is None
    config = prometheus_config(docs)
    assert 'alerting' not in config
    assert all(j['job_name'] != 'alertmanager' for j in config['scrape_configs'])


def test_alertmanager_failures_alert():
    rules = {r['alert']: r for g in ALERTS['groups'] for r in g['rules'] if 'alert' in r}
    assert 'alertmanager_notifications_failed_total{job="alertmanager"}' in rules['AlertmanagerNotificationsFailing']['expr']
    assert rules['AlertmanagerDown']['expr'] == 'up{job="alertmanager"} == 0'
    for name in ('AlertmanagerNotificationsFailing', 'AlertmanagerDown'):
        assert rules[name]['labels']['severity'] == 'warning'
        assert rules[name]['annotations']['runbook_url'].endswith('prometheus/README.md#alertmanager')
