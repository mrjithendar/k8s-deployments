"""moks-rag's ML data in Prometheus: the rag-data alerts read what rag-api exports from its database rag (moks-rag
docs/ML.md "Data") through scrape job rag-api, and the database itself comes from postgres_databases.rag."""
from pathlib import Path
import re

import yaml

ROOT = Path(__file__).resolve().parents[1]
ALERTS = yaml.safe_load((ROOT / 'deploy/minikube/observability/prometheus/files/alerts.yml').read_text())
VALUES = (ROOT / 'deploy/minikube/observability/prometheus/values.yaml').read_text()


def rules():
    group = next(g for g in ALERTS['groups'] if g['name'] == 'rag-data')
    return {r['alert']: r for r in group['rules']}


def test_rag_data_alerts_read_the_rag_api_job():
    found = rules()
    assert set(found) == {'RagEvalNotRunning', 'RagEvalRecallBelowFloor', 'RagDatabaseUnreachable', 'RagDataLayerFailing'}
    assert re.search(r'^\s*- job_name: rag-api$', VALUES, re.M), 'the scrape job the alerts select'
    for name, rule in found.items():
        metrics = re.findall(r'\b(rag_[a-z0-9_]+)\{', rule['expr'])
        assert metrics, name
        assert rule['expr'].count('job="rag-api"') == len(metrics), name
        assert rule['labels']['severity'] in ('info', 'warning', 'critical'), name
        assert rule['annotations']['summary'] and rule['annotations']['description'], name


def test_recall_floor_is_the_owners_and_staleness_is_two_weekly_runs():
    found = rules()
    floor = found['RagEvalRecallBelowFloor']['expr']
    # No number of ours: rag-api exports the owner's EVAL_RECALL_FLOORS, matched per collection.
    assert 'rag_eval_recall_at_3_floor' in floor and 'on (collection)' in floor
    assert not re.search(r'<\s*0?\.\d', floor)
    assert '14 * 86400' in found['RagEvalNotRunning']['expr']
    assert 'outcome="error"' in found['RagDataLayerFailing']['expr']


def test_contabo_has_the_rag_database_under_its_own_secret_name():
    tfvars = (ROOT / 'minikube-infrastructure/vars/contabo-k3s.tfvars').read_text()
    assert re.search(r'^\s*rag\s*=\s*\{ namespace = "rag", secret_name = "postgres-rag-credentials" \}', tfvars, re.M)
    assert re.search(r'^\s*litellm\s*=\s*\{ namespace = "rag" \}', tfvars, re.M)  # keeps postgres-db-credentials
