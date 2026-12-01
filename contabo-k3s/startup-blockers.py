#!/usr/bin/env python3
"""ValidatingAdmissionPolicies that would keep the k3s server from starting.

Reads `kubectl get validatingadmissionpolicies -o json` on stdin and prints one line per policy that refuses writes
while the API server starts: failurePolicy Fail (the default), parameters from a paramKind, and rules that cover
CustomResourceDefinition creates or updates. A starting API server cannot resolve the paramKind yet, so such a policy
refuses every request it matches, and k3s exits when its own CRD update is refused; systemd starts it again and the
same happens, for ever (Contabo, 2026-12-01: Gatekeeper's generated policies, 84 restarts in 13 minutes).

    startup-blockers.py < policies.json
    startup-blockers.py --kubectl k3s kubectl     # runs `<that> get validatingadmissionpolicies -o json` itself

Exit status: 0 none, 1 found (listed on stdout), 2 the input is not a list of policies, 3 --kubectl failed (no API).
ansible/admission-guard.yml runs it on the server (--kubectl k3s kubectl) before k3s-ansible restarts the server; the
policies go straight from kubectl to this script, never through Ansible, whose templating turns JSON into a dict.
"""
import json
import subprocess
import sys

CRD_GROUP = 'apiextensions.k8s.io'
CRD_RESOURCE = 'customresourcedefinitions'


def covers_crd_writes(rule):
    """Whether a NamedRuleWithOperations matches creating or updating a CustomResourceDefinition."""
    groups = rule.get('apiGroups') or []
    resources = rule.get('resources') or []
    operations = rule.get('operations') or []
    scope = rule.get('scope', '*')
    return (
        any(g in ('*', CRD_GROUP) for g in groups)
        and any(r in ('*', '*/*', CRD_RESOURCE) for r in resources)
        and any(o in ('*', 'CREATE', 'UPDATE') for o in operations)
        and scope in ('*', 'Cluster')
    )


def blocks_startup(policy):
    spec = policy.get('spec') or {}
    if spec.get('failurePolicy', 'Fail') != 'Fail' or not spec.get('paramKind'):
        return False
    match = spec.get('matchConstraints') or {}
    if any(covers_crd_writes(r) for r in match.get('excludeResourceRules') or []):
        return False
    return any(covers_crd_writes(r) for r in match.get('resourceRules') or [])


def read_policies(argv):
    """The policies as text: from `<kubectl...> get validatingadmissionpolicies -o json`, or stdin."""
    if argv[:1] != ['--kubectl']:
        return sys.stdin.read()
    if len(argv) < 2:
        print('--kubectl needs a command, e.g. --kubectl k3s kubectl', file=sys.stderr)
        sys.exit(2)
    command = argv[1:] + ['get', 'validatingadmissionpolicies', '-o', 'json', '--request-timeout=20s']
    try:
        out = subprocess.run(command, capture_output=True, text=True, check=False, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f'Cannot read the policies: {error}', file=sys.stderr)
        sys.exit(3)
    if out.returncode != 0:
        print(f'Cannot read the policies: {out.stderr.strip()[:300] or "no output"}', file=sys.stderr)
        sys.exit(3)
    return out.stdout


def main(argv=None):
    text = read_policies(sys.argv[1:] if argv is None else argv)
    try:
        policies = json.loads(text)
        items = policies['items']
        assert isinstance(items, list)
    except (ValueError, KeyError, TypeError, AssertionError):
        print('Not a list of ValidatingAdmissionPolicies (kubectl get validatingadmissionpolicies -o json).',
              file=sys.stderr)
        return 2
    found = [p for p in items if blocks_startup(p)]
    for policy in found:
        kind = policy['spec']['paramKind']
        print(f"{policy['metadata']['name']}: failurePolicy Fail, parameters from {kind.get('kind')} "
              f"({kind.get('apiVersion')}), matches CustomResourceDefinition writes")
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main())
