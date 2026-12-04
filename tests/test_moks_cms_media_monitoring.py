"""MOKS-CMS AI media generation alerts (moks-cms D-147): one group, reading only the web app's moks_media_* metrics
(job jithendar-com), each with a runbook. The dashboard is mrjithendar/monitoring jithendar-com-ai-media."""
from pathlib import Path
import re

import yaml

ROOT = Path(__file__).resolve().parents[1]
ALERTS = yaml.safe_load((ROOT / 'deploy/minikube/observability/prometheus/files/alerts.yml').read_text())
GROUP = next(g for g in ALERTS['groups'] if g['name'] == 'moks-cms-media')
# What moks-cms src/lib/metrics.ts exports (counters, histograms and database gauges).
EXPORTED = {'moks_media_jobs_total', 'moks_media_jobs_completed_total', 'moks_media_jobs_failed_total', 'moks_media_jobs_cancelled_total',
            'moks_media_jobs_active', 'moks_media_oldest_active_job_seconds', 'moks_media_worker_pods_active',
            'moks_media_litellm_requests_total', 'moks_media_litellm_errors_total', 'moks_media_generation_retries_total',
            'moks_media_assets_stored_total'}


def test_the_alerts_the_brief_asks_for():
    assert [r['alert'] for r in GROUP['rules']] == ['MoksMediaHighFailureRate', 'MoksMediaQueueBacklog', 'MoksMediaWorkerPodFailures',
                                                    'MoksMediaLiteLLMErrors', 'MoksMediaLongRunningJob']


def test_every_alert_reads_the_web_apps_metrics_and_has_a_runbook():
    for rule in GROUP['rules']:
        metrics = set(re.findall(r'\b(moks_media_[a-z_]+)\b', rule['expr']))
        assert metrics and metrics <= EXPORTED, rule['alert']
        selectors = re.findall(r'moks_media_[a-z_]+\{([^}]*)\}', rule['expr'])
        assert selectors and all('job="jithendar-com"' in s for s in selectors), rule['alert']
        assert rule['annotations']['runbook_url'].startswith('https://github.com/mrjithendar/moks-cms/')
        assert rule['labels']['severity'] in {'warning', 'critical'}
        assert rule['expr'].count('(') == rule['expr'].count(')')
