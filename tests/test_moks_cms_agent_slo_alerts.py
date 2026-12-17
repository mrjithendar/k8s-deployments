"""MOKS-CMS agent SLO rules in the Prometheus chart (moks-cms D-412, KAN-207): the two groups generated in
mrjithendar/moks-cms (docs/seo/alerts-for-minikube-repo.yaml, from docs/slo/prometheus-rules.yml) are in
files/alerts.yml, and Alertmanager groups SLO alerts by alertname and slo so each SLO gives one notification per
state change, with the resolved notice the site's webhook prints as recovery."""
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/observability/prometheus'
ALERTS = yaml.safe_load((CHART / 'files/alerts.yml').read_text())
GROUPS = {g['name']: g for g in ALERTS['groups']}


def test_the_slo_recording_rules_are_complete():
    rules = GROUPS['jithendar-com-agent-slo-records']['rules']
    assert len(rules) == 22
    for r in rules:
        assert r['record'].startswith('slo:') and r['expr'].strip(), r
        assert r['labels']['slo'], r['record']
        assert 'for' not in r and 'annotations' not in r, r['record']


def test_the_slo_alerts_carry_their_slo_runbook_and_recovery():
    rules = GROUPS['jithendar-com-agent-slo']['rules']
    assert len(rules) == 7
    for r in rules:
        assert r['alert'].startswith('AgentSlo'), r['alert']
        assert r['labels']['slo'] and r['labels']['severity'] in {'critical', 'warning', 'info'}, r['alert']
        assert r['annotations']['summary'].strip() and r['annotations']['recovery'].strip(), r['alert']
        assert r['annotations']['runbook_url'].startswith('https://'), r['alert']


def test_alertmanager_groups_slo_alerts_by_alertname_and_slo():
    out = subprocess.check_output(['helm', 'template', 'prometheus', str(CHART), '-n', 'monitoring',
                                   '-s', 'templates/alertmanager-config.yaml'], text=True)
    config = yaml.safe_load(next(d for d in yaml.safe_load_all(out) if d)['data']['alertmanager.yml'])
    routes = config['route']['routes']
    slo = next(r for r in routes if r['matchers'] == ['slo=~".+"'])
    assert slo == {'receiver': 'site', 'matchers': ['slo=~".+"'], 'group_by': ['alertname', 'slo']}
    # The info route comes first, so slow-burn (info) SLO alerts stay in Prometheus.
    assert routes.index({'matchers': ['severity="info"'], 'receiver': 'discard'}) < routes.index(slo)
    site = next(r for r in config['receivers'] if r['name'] == 'site')
    assert site['webhook_configs'][0]['send_resolved'] is True
