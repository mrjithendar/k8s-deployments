"""Istio's charts and images (minikube-infrastructure/istio.tf): Istio's chart repositories and registry.istio.io refuse
anonymous downloads (2026-12-17), so the charts are unchanged copies from the release tarball and the images come from
Docker Hub."""
from pathlib import Path
import re

import yaml

ROOT = Path(__file__).resolve().parents[1]
ISTIO_TF = (ROOT / 'minikube-infrastructure/istio.tf').read_text()
CHARTS = ROOT / 'deploy/minikube/istio/charts'


def test_istio_charts_are_the_vendored_copies_of_one_release():
    version, sha = (CHARTS / 'RELEASE').read_text().split()
    assert re.fullmatch(r'\d+\.\d+\.\d+', version) and re.fullmatch(r'[0-9a-f]{64}', sha)
    for name in ('base', 'cni', 'istiod', 'gateway'):
        chart = yaml.safe_load((CHARTS / name / 'Chart.yaml').read_text())
        assert chart['name'] == name and str(chart['version']) == version, name
        assert re.search(r'chart\s*=\s*"\$\{local\.minikube\}/istio/charts/' + name + '"', ISTIO_TF), name
    assert 'repository' not in re.sub(r'#.*', '', ISTIO_TF)


def test_istio_images_come_from_docker_hub():
    for values in ('cni.yaml', 'istiod.yaml'):
        doc = yaml.safe_load((ROOT / 'deploy/minikube/istio' / values).read_text())
        assert doc['global']['hub'] == 'docker.io/istio', values
    for path in (ROOT / 'deploy/minikube').rglob('*.yaml'):
        if CHARTS in path.parents:
            continue
        assert 'registry.istio.io' not in re.sub(r'#.*', '', path.read_text()), path
