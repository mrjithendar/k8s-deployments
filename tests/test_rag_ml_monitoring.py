"""moks-rag's models in Prometheus (moks-rag docs/ML.md "Metrics and alerts"): the rag-ml alerts read what rag-api
exports from its model registry and training runs, through scrape job rag-api."""
from pathlib import Path
import re

import yaml

ROOT = Path(__file__).resolve().parents[1]
ALERTS = yaml.safe_load((ROOT / 'deploy/minikube/observability/prometheus/files/alerts.yml').read_text())


def rules():
    group = next(g for g in ALERTS['groups'] if g['name'] == 'rag-ml')
    return {r['alert']: r for r in group['rules']}


def test_rag_ml_alerts_read_the_rag_api_job():
    found = rules()
    assert set(found) == {'RagMlModelFallback', 'RagMlSearchFallbacks', 'RagMlRunFailed'}
    for name, rule in found.items():
        metrics = re.findall(r'\b(rag_[a-z0-9_]+)\{', rule['expr'])
        assert metrics, name
        assert rule['expr'].count('job="rag-api"') == len(metrics), name
        assert rule['labels']['severity'] == 'warning', name
        assert rule['annotations']['summary'] and rule['annotations']['description'], name


def test_what_each_alert_watches():
    found = rules()
    fallback = found['RagMlModelFallback']['expr']
    assert 'rag_ml_fallback' in fallback and 'by (model, collection, reason)' in fallback
    assert 'rag_api_ml_fallbacks_total' in found['RagMlSearchFallbacks']['expr']
    run = found['RagMlRunFailed']['expr']
    # The latest failed run is newer than the latest finished one, also when none ever finished.
    assert 'status="failed"' in run and 'status="finished"' in run and 'or vector(0)' in run
