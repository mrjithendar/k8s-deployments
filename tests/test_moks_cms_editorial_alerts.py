"""MOKS-CMS editorial alert rules in the Prometheus chart (KAN-165, moks-cms D-396): the 33 rules generated in
mrjithendar/moks-cms (docs/seo/alerts-for-minikube-repo.yaml) are in files/alerts.yml, every rule is complete, the jobs
they read are scraped, events the site's web worker already emails are not emailed again by Alertmanager, and
`promtool` accepts the file and fires the rules as written (run when promtool is on PATH; CI installs it)."""
import os
from pathlib import Path
import re
import shutil
import subprocess

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'deploy/minikube/observability/prometheus'
RULES_FILE = CHART / 'files/alerts.yml'
ALERTS = yaml.safe_load(RULES_FILE.read_text())
EDITORIAL_GROUPS = ['jithendar-com-seo', 'jithendar-com-seo-agent', 'jithendar-com-seo-ml', 'jithendar-com-lab-cloud',
                    'jithendar-com-news', 'jithendar-com-cache-bus']
# Events the web worker emails itself (moks-cms D-357): spend, agent down, schedules, backups.
WORKER_DELIVERED = {'LiteLlmBudget80', 'LiteLlmBudgetSpent', 'SeoAgentLegacyFallback', 'SchedulesNotDispatched',
                    'ScheduleStartFailed', 'BackupOverdue', 'BackupFailedRecently'}
PROMTOOL = shutil.which('promtool')


def groups():
    return {g['name']: g for g in ALERTS['groups']}


def rules():
    return {r['alert']: r for g in ALERTS['groups'] for r in g['rules'] if 'alert' in r}


def editorial_rules():
    return [r for name in EDITORIAL_GROUPS for r in groups()[name]['rules']]


def render(*extra):
    out = subprocess.check_output(['helm', 'template', 'prometheus', str(CHART), '-n', 'monitoring', *extra], text=True)
    return [d for d in yaml.safe_load_all(out) if d]


def test_the_editorial_groups_are_in_the_chart_with_49_complete_rules():
    names = [g['name'] for g in ALERTS['groups']]
    assert len(names) == len(set(names)), 'group names must be unique'
    for name in EDITORIAL_GROUPS:
        assert name in names
    alerts = [r['alert'] for g in ALERTS['groups'] for r in g['rules'] if 'alert' in r]
    assert len(alerts) == len(set(alerts)), 'alert names must be unique across the file'
    editorial = editorial_rules()
    # 33 + KAN-188 sync: indexing protection (2), emergency mode and the Lab worker (4), Lab cloud (10).
    assert len(editorial) == 49
    for r in editorial:
        assert r['expr'].strip(), r['alert']
        assert r['labels']['severity'] in {'critical', 'warning', 'info'}, r['alert']
        assert r['annotations']['summary'].strip(), r['alert']
        assert r['annotations']['runbook_url'].startswith('https://'), r['alert']


def test_the_jobs_the_rules_read_are_scraped():
    config = next(d for d in render('-s', 'templates/config.yaml') if d['kind'] == 'ConfigMap')
    scraped = {j['job_name'] for j in yaml.safe_load(config['data']['prometheus.yml'])['scrape_configs']}
    used = {m for r in editorial_rules() for m in re.findall(r'job="([^"]+)"', r['expr'])}
    assert used == {'jithendar-com', 'seo-agent'}
    assert used <= scraped


def test_worker_delivered_events_stay_in_prometheus_without_a_second_email():
    labelled = {r['alert'] for r in editorial_rules() if r['labels'].get('delivered_by') == 'web-worker'}
    assert labelled == WORKER_DELIVERED
    docs = render()
    cm = next(d for d in docs if d['kind'] == 'ConfigMap' and d['metadata']['name'] == 'alertmanager-config')
    routes = yaml.safe_load(cm['data']['alertmanager.yml'])['route']['routes']
    assert {'receiver': 'discard', 'matchers': ['delivered_by="web-worker"']} in routes
    assert {'receiver': 'discard', 'matchers': ['severity="info"']} in routes
    # The warnings and criticals not delivered by the worker still reach the site.
    reaching = [r['alert'] for r in editorial_rules() if r['labels']['severity'] != 'info' and 'delivered_by' not in r['labels']]
    assert {'SeoAgentDown', 'CacheBusDisconnected', 'NewsJobFailingRepeatedly'} <= set(reaching)


@pytest.mark.skipif(PROMTOOL is None, reason='promtool not on PATH (CI installs it)')
def test_promtool_accepts_the_rules_file():
    out = subprocess.run([PROMTOOL, 'check', 'rules', str(RULES_FILE)], capture_output=True, text=True)
    assert out.returncode == 0, out.stdout + out.stderr


def expected(rule, labels):
    """The firing alert as promtool reports it: the rule's labels plus the series', annotations with $labels filled in."""
    def fill(text):
        return re.sub(r'\{\{\s*\$labels\.(\w+)\s*\}\}', lambda m: labels.get(m.group(1), ''), text)
    return {'exp_labels': {'alertname': rule['alert'], **rule['labels'], **labels},
            'exp_annotations': {k: fill(v) for k, v in rule['annotations'].items()}}


# (rule, input series, minutes until it must fire, series labels the alert keeps). `for` must hold before firing.
CASES = [
    ('JithendarComDown', {'up{job="jithendar-com", instance="web-1:9464"}': '0x20'}, 6, {'job': 'jithendar-com', 'instance': 'web-1:9464'}),
    ('SeoAgentDown', {'up{job="seo-agent", instance="seo-agent:8000"}': '0x20'}, 11, {}),
    ('CacheBusDisconnected', {'cache_bus_connected{job="jithendar-com", role="subscriber", instance="web-1:9464"}': '0x30'}, 16, {}),
    ('NewsJobFailingRepeatedly', {'news_job_consecutive_failures{job="seo-agent", news_job="digest"}': '2x20'}, 6, {'news_job': 'digest'}),
    ('BackupFailedRecently', {'moks_backup_last_failure_timestamp_seconds{job="jithendar-com"}': '200x30',
                              'moks_backup_last_success_timestamp_seconds{job="jithendar-com"}': '100x30'}, 16, {}),
]


@pytest.mark.skipif(PROMTOOL is None, reason='promtool not on PATH (CI installs it)')
def test_promtool_fires_the_rules_as_written(tmp_path):
    all_rules = rules()
    tests = []
    for name, series, minutes, labels in CASES:
        rule = all_rules[name]
        before = max(0, int(re.fullmatch(r'(\d+)m', rule.get('for', '0m')).group(1)) - 1)
        tests.append({
            'interval': '1m',
            'input_series': [{'series': s, 'values': v} for s, v in series.items()],
            'alert_rule_test': [
                # Not yet: `for` has not passed.
                {'eval_time': f'{before}m', 'alertname': name, 'exp_alerts': []} if rule.get('for') else None,
                {'eval_time': f'{minutes}m', 'alertname': name, 'exp_alerts': [expected(rule, labels)]},
            ],
        })
        tests[-1]['alert_rule_test'] = [t for t in tests[-1]['alert_rule_test'] if t]
    spec = tmp_path / 'editorial.test.yml'
    spec.write_text(yaml.safe_dump({'rule_files': [str(RULES_FILE)], 'evaluation_interval': '1m', 'tests': tests}, sort_keys=False))
    out = subprocess.run([PROMTOOL, 'test', 'rules', str(spec)], capture_output=True, text=True)
    assert out.returncode == 0, out.stdout + out.stderr


def test_the_chart_matches_moks_cms_s_generated_groups_when_that_checkout_is_here():
    """KAN-188 item 37: the copy here is the moks-cms handoff file, group for group (skipped without a checkout)."""
    source = Path(os.environ.get('MOKS_CMS_DIR', ROOT.parent / 'moks-cms')) / 'docs/seo/alerts-for-minikube-repo.yaml'
    if not source.exists():
        pytest.skip(f'{source} not here')
    generated = {g['name']: g for g in yaml.safe_load(source.read_text())['groups']}
    for name, group in generated.items():
        assert groups()[name] == group, name
