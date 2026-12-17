"""moks-lab-sweeper: the cloud-side expiry of MOKS-CMS Lab resources (Jira KAN-210, moks-cms decision D-415).

Runs on a schedule inside the sandbox account and needs nothing from K3s or the CMS. It mirrors labOwnership() and
cloudSideSweep() in moks-cms src/lib/lab-cloud/ownership.ts and reconciler.ts: a resource is deleted only when all
three Lab tags are present and well-formed and its expiry has passed. Partly tagged resources are left for the CMS
reconciler to quarantine; untagged ones are never touched. Its IAM role can delete only resources tagged
moks:owner=moks-lab, so a bug here cannot reach anything else.
"""
from __future__ import annotations

import json
import os
import re
from datetime import datetime, timezone

OWNER_KEY, OWNER_VALUE = 'moks:owner', 'moks-lab'
EXPERIMENT_KEY = 'moks:experiment'
EXPIRES_KEY = 'moks:expires-at'
EXPERIMENT = re.compile(r'^[a-z0-9][a-z0-9-]{2,47}$')


def ownership(tags: dict[str, str]) -> tuple[str, str | None, datetime | None]:
    """('verified' | 'partial' | 'foreign', experiment, expires_at), as labOwnership() decides it."""
    if not any(k in tags for k in (OWNER_KEY, EXPERIMENT_KEY, EXPIRES_KEY)):
        return 'foreign', None, None
    owner_ok = tags.get(OWNER_KEY) == OWNER_VALUE
    exp = tags.get(EXPERIMENT_KEY)
    exp = exp if isinstance(exp, str) and EXPERIMENT.match(exp) else None
    expires = None
    raw = tags.get(EXPIRES_KEY)
    if isinstance(raw, str):
        try:
            expires = datetime.fromisoformat(raw)
            if expires.tzinfo is None:
                expires = expires.replace(tzinfo=timezone.utc)
        except ValueError:
            expires = None
    verdict = 'verified' if owner_ok and exp and expires else 'partial'
    return verdict, exp, expires


def cleanup_due(tags: dict[str, str], now: datetime) -> bool:
    verdict, _, expires = ownership(tags)
    return verdict == 'verified' and expires is not None and expires <= now


def _delete(arn: str, session) -> None:
    service = arn.split(':')[2]
    region = arn.split(':')[3] or None
    if service == 'lambda':
        name = arn.split(':function:')[1].split(':')[0]
        client = session.client('lambda', region_name=region)
        try:
            client.delete_function_url_config(FunctionName=name)
        except client.exceptions.ResourceNotFoundException:
            pass
        client.delete_function(FunctionName=name)
    elif service == 'logs':
        name = arn.split(':log-group:')[1].removesuffix(':*')
        session.client('logs', region_name=region).delete_log_group(logGroupName=name)
    elif service == 'iam':
        name = arn.split(':role/')[1].split('/')[-1]
        iam = session.client('iam')
        for p in iam.list_attached_role_policies(RoleName=name)['AttachedPolicies']:
            iam.detach_role_policy(RoleName=name, PolicyArn=p['PolicyArn'])
        iam.delete_role(RoleName=name)
    else:
        raise ValueError(f'not a resource type the sweeper deletes: {service}')


def sweep(listing: list[tuple[str, dict[str, str]]], remove, now: datetime, dry_run: bool = False) -> dict[str, list[str]]:
    """Delete what is due; the same decisions as cloudSideSweep(). With dry_run nothing is deleted: what would go is
    reported under 'would_delete'. An ARN listed twice (the tagging API and the IAM listing) is decided once."""
    out: dict[str, list[str]] = {'deleted': [], 'would_delete': [], 'skipped': [], 'failed': []}
    seen: set[str] = set()
    for arn, tags in listing:
        if arn in seen:
            continue
        seen.add(arn)
        if not cleanup_due(tags, now):
            out['skipped'].append(arn)
            continue
        if dry_run:
            out['would_delete'].append(arn)
            continue
        try:
            remove(arn)
            out['deleted'].append(arn)
        except Exception:  # noqa: BLE001 - one failure must not stop the rest; the CMS reconciler alerts on it
            out['failed'].append(arn)
    return out


def lab_roles(iam) -> list[tuple[str, dict[str, str]]]:
    """IAM roles are global, and the regional tagging API may not list them: read moks-lab-* roles from IAM itself."""
    found: list[tuple[str, dict[str, str]]] = []
    for page in iam.get_paginator('list_roles').paginate():
        for role in page['Roles']:
            if not role['RoleName'].startswith('moks-lab-'):
                continue
            tags = iam.list_role_tags(RoleName=role['RoleName']).get('Tags', [])
            found.append((role['Arn'], {t['Key']: t['Value'] for t in tags}))
    return found


def handler(event, context):  # pragma: no cover - runs in AWS
    import boto3

    session = boto3.session.Session()
    dry_run = os.environ.get('DRY_RUN', 'false').lower() == 'true'
    listing: list[tuple[str, dict[str, str]]] = []
    for region in [r for r in os.environ.get('REGIONS', '').split(',') if r]:
        pages = session.client('resourcegroupstaggingapi', region_name=region).get_paginator('get_resources')
        for page in pages.paginate(TagFilters=[{'Key': OWNER_KEY, 'Values': [OWNER_VALUE]}]):
            for r in page['ResourceTagMappingList']:
                listing.append((r['ResourceARN'], {t['Key']: t['Value'] for t in r.get('Tags', [])}))
    listing.extend(lab_roles(session.client('iam')))
    result = sweep(listing, lambda arn: _delete(arn, session), datetime.now(timezone.utc), dry_run=dry_run)
    print(json.dumps({k: len(v) for k, v in result.items()} | {'dry_run': dry_run, 'deleted_arns': result['deleted'],
                                                              'would_delete_arns': result['would_delete'],
                                                              'failed_arns': result['failed']}))
    return result
