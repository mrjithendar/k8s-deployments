#!/usr/bin/env python3
"""Read-only look at one node through the Kubernetes API, for the linux_desktop role. Runs on the control-plane node
(`k3s kubectl`, the node's admin kubeconfig) and prints one JSON object: the node, the pods bound to it, the persistent
volumes, `kubectl top`, and the node's memory and CPU history from Prometheus when it answers. Only GET requests.
Pod specs are cut down to what the preflight needs: their environment, which may hold secrets, is not printed.
Arguments: <node name> <history window, e.g. 7d>"""
import json
import subprocess
import sys
import urllib.parse

NODE, WINDOW = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else '7d')
KUBECTL = ['k3s', 'kubectl', '--request-timeout=30s']
PROMETHEUS = '/api/v1/namespaces/monitoring/services/http:prometheus:9090/proxy/prometheus/api/v1/query'


def kubectl(*args):
    done = subprocess.run(KUBECTL + list(args), capture_output=True, text=True, timeout=90)
    if done.returncode != 0:
        raise RuntimeError(f"kubectl {' '.join(args[:3])}: {done.stderr.strip()[:300]}")
    return done.stdout


def trim_pod(pod):
    def containers(items):
        return [{'name': c.get('name'), 'restartPolicy': c.get('restartPolicy'),
                 'resources': {'requests': (c.get('resources') or {}).get('requests') or {}}} for c in items or []]
    spec, status = pod.get('spec', {}), pod.get('status', {})
    return {
        'metadata': {'name': pod['metadata']['name'], 'namespace': pod['metadata'].get('namespace'),
                     'ownerReferences': [{'kind': o.get('kind')} for o in pod['metadata'].get('ownerReferences', [])]},
        'spec': {'containers': containers(spec.get('containers')), 'initContainers': containers(spec.get('initContainers')),
                 'overhead': spec.get('overhead'),
                 'volumes': [{'persistentVolumeClaim': {'claimName': v['persistentVolumeClaim']['claimName']}}
                             for v in spec.get('volumes', []) if v.get('persistentVolumeClaim')]},
        'status': {'phase': status.get('phase'),
                   'containerStatuses': [{'ready': s.get('ready'), 'restartCount': s.get('restartCount')}
                                         for s in status.get('containerStatuses') or []]},
    }


def prometheus(query):
    path = PROMETHEUS + '?' + urllib.parse.urlencode({'query': query})
    try:
        answer = json.loads(kubectl('get', '--raw', path))
        result = answer.get('data', {}).get('result', [])
        return float(result[0]['value'][1]) if result else None
    except (RuntimeError, ValueError, KeyError, IndexError, subprocess.TimeoutExpired):
        return None


def main():
    node = json.loads(kubectl('get', 'node', NODE, '-o', 'json'))
    pods = json.loads(kubectl('get', 'pods', '-A', '--field-selector', f'spec.nodeName={NODE}', '-o', 'json'))
    pvs = json.loads(kubectl('get', 'pv', '-o', 'json'))
    try:
        fields = kubectl('top', 'node', NODE, '--no-headers').split()
        top = {'cpu': fields[1], 'cpu_percent': fields[2], 'memory': fields[3], 'memory_percent': fields[4]}
    except (RuntimeError, IndexError, subprocess.TimeoutExpired):
        top = None
    selector = f'job="kubernetes-cadvisor",node="{NODE}"'
    history = {
        'window': WINDOW,
        'node_memory_max': prometheus(f'max_over_time(container_memory_working_set_bytes{{{selector},id="/"}}[{WINDOW}])'),
        'pods_memory_max': prometheus(
            f'max(max_over_time(container_memory_working_set_bytes{{{selector},id=~"/kubepods(\\\\.slice)?"}}[{WINDOW}]))'),
        'node_cpu_max': prometheus(
            f'max_over_time(rate(container_cpu_usage_seconds_total{{{selector},id="/"}}[5m])[{WINDOW}:5m])'),
        'node_cpu_avg': prometheus(
            f'avg_over_time(rate(container_cpu_usage_seconds_total{{{selector},id="/"}}[5m])[{WINDOW}:5m])'),
    }
    print(json.dumps({
        'node': {'metadata': {'name': node['metadata']['name'], 'labels': node['metadata'].get('labels', {})},
                 'spec': {'unschedulable': node.get('spec', {}).get('unschedulable', False)},
                 'status': {k: node.get('status', {}).get(k) for k in ('conditions', 'capacity', 'allocatable')}},
        'pods': {'items': [trim_pod(p) for p in pods.get('items', [])]},
        'pvs': {'items': [{'metadata': {'name': pv['metadata']['name']},
                           'spec': {k: pv.get('spec', {}).get(k) for k in ('nodeAffinity', 'claimRef', 'capacity',
                                                                          'persistentVolumeReclaimPolicy')}}
                          for pv in pvs.get('items', [])]},
        'top': top,
        'history': history,
    }))


if __name__ == '__main__':
    main()
