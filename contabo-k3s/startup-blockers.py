#!/usr/bin/env python3
"""ValidatingAdmissionPolicies that would keep the k3s server from starting.

Reads `kubectl get validatingadmissionpolicies -o json` on stdin and prints one line per policy that refuses writes
while the API server starts: failurePolicy Fail (the default), parameters from a paramKind, and rules that cover
CustomResourceDefinition creates or updates. A starting API server cannot resolve the paramKind yet, so such a policy
refuses every request it matches, and k3s exits when its own CRD update is refused; systemd starts it again and the
same happens, for ever (Contabo, 2026-12-01: Gatekeeper's generated policies, 84 restarts in 13 minutes).

Exit status: 0 none, 1 found (listed on stdout), 2 the input is not a list of policies.
ansible/admission-guard.yml runs this before k3s-ansible restarts the server.
"""
import json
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


def main():
    try:
        policies = json.load(sys.stdin)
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
