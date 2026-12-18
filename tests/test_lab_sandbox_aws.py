"""terraform/modules/lab-sandbox-aws: the AWS side of a MOKS-CMS Lab sandbox account (Jira KAN-208, KAN-210; moks-cms
D-413, D-415). No AWS access: the Terraform is read as text and the sweeper's decisions are run on fixtures. The module
is code only, so no workflow may apply it."""
from datetime import datetime, timedelta, timezone
import importlib.util
from pathlib import Path
import re

import pytest

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / 'terraform/modules/lab-sandbox-aws'
MAIN = (MODULE / 'main.tf').read_text()
spec = importlib.util.spec_from_file_location('lab_sweeper', MODULE / 'sweeper/sweeper.py')
sweeper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sweeper)

NOW = datetime(2026, 12, 17, 12, 0, tzinfo=timezone.utc)
PAST = (NOW - timedelta(minutes=1)).isoformat()
FUTURE = (NOW + timedelta(hours=1)).isoformat()
LAB = {'moks:owner': 'moks-lab', 'moks:experiment': 'exp-demo', 'moks:expires-at': PAST}


def statement(sid):
    m = re.search(r'statement \{\s*sid\s*=\s*"' + sid + r'"(.*?)\n  \}\n', MAIN, re.S)
    assert m, sid
    return m.group(1)


def block(kind, name):
    m = re.search(r'(?:data|resource) "' + kind + '" "' + name + r'" \{(.*?)\n\}\n', MAIN, re.S)
    assert m, f'{kind}.{name}'
    return m.group(1)


def test_roles_trust_only_their_own_service_account_and_audience():
    for name, subject in (('broker_trust', 'var.broker_subject'), ('cleanup_trust', 'var.cleanup_subject')):
        trust = block('aws_iam_policy_document', name)
        assert '"sts:AssumeRoleWithWebIdentity"' in trust
        assert 'aws_iam_openid_connect_provider.k3s.arn' in trust
        assert '"${local.issuer}:aud"' in trust and '[var.oidc_audience]' in trust
        assert '"${local.issuer}:sub"' in trust and f'[{subject}]' in trust
        assert 'StringLike' not in trust
    assert 'max_session_duration = 3600' in block('aws_iam_role', 'broker')


def test_broker_creates_roles_only_with_the_boundary_and_never_escalates():
    assert 'iam:PermissionsBoundary' in statement('LabRolesWithBoundary') and 'local.boundary' in statement('LabRolesWithBoundary')
    assert 'local.basic_exec' in statement('LambdaBasicExecutionOnly')
    assert 'lambda.amazonaws.com' in statement('PassToLambdaOnly')
    assert 'aws:RequestedRegion' in statement('ExperimentInRegion') and 'var.regions' in statement('ExperimentInRegion')
    never = re.search(r'never = \[(.*?)\]', MAIN, re.S).group(1)
    for action in ('iam:CreateUser', 'iam:CreateAccessKey', 'iam:PutRolePolicy', 'iam:UpdateAssumeRolePolicy',
                   'iam:DeleteRolePermissionsBoundary', 'iam:CreatePolicyVersion', 'organizations:*', 'sts:AssumeRole'):
        assert f'"{action}"' in never
    assert 'effect    = "Deny"' in statement('NeverEscalate')
    assert '"NONE"' in statement('NoPublicFunctionUrl') and '["*"]' in statement('NoPublicInvoke')
    for own in ('aws_iam_role.broker.arn', 'aws_iam_role.cleanup.arn', 'aws_iam_policy.boundary.arn', 'aws_lambda_function.sweeper.arn'):
        assert own in statement('NeverTouchThisModule')
    # The broker's IAM actions name only moks-lab-* roles.
    for sid in ('LabRolesOnly', 'LabRolesWithBoundary', 'LambdaBasicExecutionOnly', 'PassToLambdaOnly'):
        assert '[local.lab_roles]' in statement(sid)


def test_boundary_allows_only_the_experiments_own_logs():
    b = block('aws_iam_policy_document', 'boundary')
    assert re.findall(r'effect\s*=\s*"(\w+)"', b) == ['Allow']
    assert '"logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"' in b
    assert 'log-group:/aws/lambda/moks-lab-*' in b


def test_cleanup_deletes_only_lab_owned_resources_and_cannot_create():
    doc = block('aws_iam_policy_document', 'delete_lab_owned')
    delete = statement('DeleteLabOwnedOnly')
    assert '"aws:ResourceTag/${local.owner_tag.key}"' in delete and '[local.owner_tag.value]' in delete
    assert 'Create' not in delete and 'Put' not in delete
    assert '"iam:Create*"' in doc and '"lambda:Create*"' in doc and '"iam:PassRole"' in doc
    # The reconciler and the sweeper use the same rule; neither is the broker.
    assert 'data.aws_iam_policy_document.delete_lab_owned.json' in block('aws_iam_role_policy', 'cleanup')
    assert 'data.aws_iam_policy_document.delete_lab_owned.json' in block('aws_iam_role_policy', 'sweeper')


def test_sweeper_runs_on_a_schedule_with_its_own_untagged_resources():
    fn = block('aws_lambda_function', 'sweeper')
    assert 'reserved_concurrent_executions = var.sweeper_reserved_concurrency' in fn and 'sweeper.handler' in fn
    assert 'DRY_RUN = var.sweeper_dry_run' in fn
    assert re.search(r'\btags\s*=\s*local.tags', fn)
    assert 'moks:owner' not in re.search(r'tags = \{(.*?)\}', MAIN).group(1)
    sched = block('aws_scheduler_schedule', 'sweeper')
    assert 'var.sweep_schedule' in sched and 'aws_lambda_function.sweeper.arn' in sched


@pytest.mark.parametrize('tags, verdict', [
    (LAB, 'verified'),
    ({}, 'foreign'),
    ({'Name': 'someone-else'}, 'foreign'),
    ({'moks:owner': 'moks-lab'}, 'partial'),
    ({**LAB, 'moks:owner': 'someone'}, 'partial'),
    ({**LAB, 'moks:experiment': 'Bad_ID'}, 'partial'),
    ({**LAB, 'moks:expires-at': 'tomorrow'}, 'partial'),
])
def test_sweeper_ownership_matches_the_cms(tags, verdict):
    assert sweeper.ownership(tags)[0] == verdict


def test_sweeper_deletes_only_verified_expired_resources_and_keeps_going_after_a_failure():
    listing = [
        ('arn:aws:lambda:eu-central-1:111111111111:function:moks-lab-exp-demo-fn', LAB),
        ('arn:aws:logs:eu-central-1:111111111111:log-group:/aws/lambda/moks-lab-exp-demo-fn', {**LAB, 'moks:expires-at': FUTURE}),
        ('arn:aws:lambda:eu-central-1:111111111111:function:moks-lab-exp-demo-partial', {'moks:owner': 'moks-lab', 'moks:expires-at': PAST}),
        ('arn:aws:lambda:eu-central-1:111111111111:function:unrelated', {'team': 'payments'}),
        ('arn:aws:iam::111111111111:role/moks-lab-exp-demo-role', LAB),
    ]
    removed = []

    def remove(arn):
        if arn.endswith('role'):
            raise PermissionError('AccessDenied')
        removed.append(arn)

    out = sweeper.sweep(listing, remove, NOW)
    assert removed == ['arn:aws:lambda:eu-central-1:111111111111:function:moks-lab-exp-demo-fn']
    assert out['deleted'] == removed
    assert out['failed'] == ['arn:aws:iam::111111111111:role/moks-lab-exp-demo-role']
    assert len(out['skipped']) == 3


def test_state_bucket_is_private_encrypted_versioned_and_tls_only():
    assert 'moks-lab-tfstate-${local.account}' in MAIN
    assert 'force_destroy = false' in block('aws_s3_bucket', 'state')
    pab = block('aws_s3_bucket_public_access_block', 'state')
    for flag in ('block_public_acls', 'block_public_policy', 'ignore_public_acls', 'restrict_public_buckets'):
        assert re.search(flag + r'\s*=\s*true', pab), flag
    assert '"BucketOwnerEnforced"' in block('aws_s3_bucket_ownership_controls', 'state')
    assert 'status = "Enabled"' in block('aws_s3_bucket_versioning', 'state')
    sse = block('aws_s3_bucket_server_side_encryption_configuration', 'state')
    assert '"AES256"' in sse and '"aws:kms"' in sse and 'var.state_kms_key_arn' in sse
    tls = block('aws_iam_policy_document', 'state')
    assert 'aws:SecureTransport' in tls and '"false"' in tls and 'effect    = "Deny"' in tls
    life = block('aws_s3_bucket_lifecycle_configuration', 'state')
    assert 'noncurrent_version_expiration' in life and 'expiration {' not in life.replace('noncurrent_version_expiration {', '')


def test_broker_reaches_only_experiment_state_and_never_the_bucket_itself():
    objects = statement('ExperimentStateObjects')
    assert '[local.state_objects]' in objects and '/experiments/*' in MAIN
    assert '"s3:GetObject", "s3:PutObject", "s3:DeleteObject"' in objects
    listing = statement('ExperimentStateList')
    assert '"s3:prefix"' in listing and '["experiments/*"]' in listing and 'StringLike' in listing
    deny = statement('NeverTouchStateBucket')
    assert 'effect    = "Deny"' in deny
    for action in ('s3:DeleteBucket', 's3:PutBucket*', 's3:DeleteObjectVersion', 's3:PutEncryptionConfiguration'):
        assert f'"{action}"' in deny
    # Cleanup and the sweeper never touch state.
    assert 's3:' not in block('aws_iam_policy_document', 'delete_lab_owned')


def test_nothing_applies_the_module():
    """Only check-lab-sandbox-aws.yml names the module, and it never gets AWS credentials, plans against AWS or applies."""
    naming = [wf for wf in (ROOT / '.github/workflows').glob('*.yml') if 'lab-sandbox-aws' in wf.read_text()]
    assert [wf.name for wf in naming] == ['check-lab-sandbox-aws.yml']
    check = naming[0].read_text()
    for forbidden in ('configure-aws-credentials', 'id-token: write', 'secrets.', 'terraform apply', '-chdir="$MODULE" plan',
                      'AWS_ACCESS_KEY_ID', 'AWS_ROLE'):
        assert forbidden not in check, forbidden
    assert 'init -backend=false' in check and 'validate' in check and 'test -no-color' in check and 'checkov' in check
    assert 'Not applied by anything in this repository' in (MODULE / 'README.md').read_text()


def _policy(name):
    return block('aws_iam_policy_document', name)


def test_broker_lambda_and_logs_name_only_lab_resources():
    """KAN-188 WS4 item 21: lambda:* and logs:* only on moks-lab-* functions and log groups, never on "*"."""
    scoped = statement('ExperimentInRegion')
    assert 'local.lab_functions' in scoped and 'local.lab_log_groups' in scoped and '"*"' not in scoped
    assert 'function:moks-lab-*' in MAIN and 'log-group:/aws/lambda/moks-lab-*' in MAIN
    wide = re.search(r'read_only_account_wide = \[(.*?)\]', MAIN, re.S).group(1)
    for action in re.findall(r'"([^"]+)"', wide):
        assert re.search(r':(List|Get|Describe)', action), action
    assert 'aws:RequestedRegion' in statement('ReadOnlyAccountWide')


def test_everything_an_experiment_creates_is_tagged_from_the_first_call():
    deny = statement('TagOnCreate')
    assert 'effect    = "Deny"' in deny and 'StringNotEquals' in deny
    assert '"aws:RequestTag/${local.owner_tag.key}"' in deny and '[local.owner_tag.value]' in deny
    creates = re.search(r'tagged_creates = \[(.*?)\]', MAIN, re.S).group(1)
    for action in ('lambda:CreateFunction', 'logs:CreateLogGroup', 'iam:CreateRole'):
        assert f'"{action}"' in creates


def test_broker_can_destroy_what_it_created():
    """Terraform reads a role's inline policies and instance profiles before deleting it."""
    roles = statement('LabRolesOnly')
    for action in ('iam:ListRolePolicies', 'iam:ListInstanceProfilesForRole', 'iam:DeleteRole', 'iam:DetachRolePolicy'):
        assert f'"{action}"' in roles


def test_cleanup_deletes_only_lab_named_and_lab_tagged_resources():
    delete = statement('DeleteLabOwnedOnly')
    for local in ('local.lab_functions', 'local.lab_log_groups', 'local.lab_roles'):
        assert local in delete
    assert 'resources = ["*"]' not in delete


def test_sweeper_dry_run_deletes_nothing_and_reports_what_it_would():
    listing = [('arn:aws:lambda:eu-central-1:111111111111:function:moks-lab-exp-demo-fn', LAB),
               ('arn:aws:iam::111111111111:role/moks-lab-exp-demo-x', LAB),
               ('arn:aws:iam::111111111111:role/moks-lab-exp-demo-x', LAB),
               ('arn:aws:lambda:eu-central-1:111111111111:function:moks-lab-exp-demo-live', {**LAB, 'moks:expires-at': FUTURE})]
    removed = []
    out = sweeper.sweep(listing, removed.append, NOW, dry_run=True)
    assert removed == [] and out['deleted'] == []
    assert out['would_delete'] == [listing[0][0], listing[1][0]]
    assert out['skipped'] == [listing[3][0]]


def test_sweeper_finds_lab_roles_in_iam_itself():
    """IAM roles are global: the sweeper reads moks-lab-* roles and their tags from IAM, not only the tagging API."""

    class Pages:
        def paginate(self):
            return [{'Roles': [{'RoleName': 'moks-lab-exp-demo-x', 'Arn': 'arn:aws:iam::1:role/moks-lab-exp-demo-x'},
                               {'RoleName': 'payments-api', 'Arn': 'arn:aws:iam::1:role/payments-api'}]}]

    class Iam:
        asked = []

        def get_paginator(self, name):
            assert name == 'list_roles'
            return Pages()

        def list_role_tags(self, RoleName):
            self.asked.append(RoleName)
            return {'Tags': [{'Key': k, 'Value': v} for k, v in LAB.items()]}

    iam = Iam()
    assert sweeper.lab_roles(iam) == [('arn:aws:iam::1:role/moks-lab-exp-demo-x', LAB)]
    assert iam.asked == ['moks-lab-exp-demo-x']


def test_discovery_bucket_serves_only_the_two_issuer_documents():
    """KAN-208: AWS reads the k3s issuer from a public bucket; only the two documents are public, ACLs stay blocked."""
    discovery = (MODULE / 'discovery.tf').read_text()
    assert 'count  = local.host_discovery ? 1 : 0' in discovery
    policy = discovery.split('data "aws_iam_policy_document" "discovery"', 1)[1].split('\nresource ', 1)[0]
    assert policy.count('actions = ["s3:GetObject"]') == 1 and '"s3:*"' in policy  # read two files; Deny without TLS
    assert '/.well-known/openid-configuration"' in policy and '/openid/v1/jwks"' in policy and '/*",\n    ]' not in policy
    access = discovery.split('resource "aws_s3_bucket_public_access_block" "discovery"', 1)[1].split('\n}', 1)[0]
    assert 'block_public_acls       = true' in access and 'ignore_public_acls      = true' in access
    variables = (MODULE / 'variables.tf').read_text()
    assert '!can(k.d) && !can(k.p) && !can(k.q)' in variables  # never a private key


def test_owner_config_is_applied_by_hand_and_starts_safe():
    """terraform/lab-sandbox: no workflow applies it; the sweeper starts in dry run; state and keys stay out of Git."""
    config = ROOT / 'terraform/lab-sandbox'
    for wf in (ROOT / '.github/workflows').glob('*.yml'):
        text = wf.read_text()
        if 'terraform/lab-sandbox' in text:
            assert wf.name == 'check-lab-sandbox-aws.yml'
            assert 'lab-sandbox apply' not in text and 'lab-sandbox plan' not in text
    variables = (config / 'variables.tf').read_text()
    assert 'variable "sweeper_dry_run"' in variables and 'default     = true' in variables.split('variable "sweeper_dry_run"')[1]
    ignored = (config / '.gitignore').read_text().split()
    assert {'*.tfstate', 'terraform.tfvars', 'k3s-jwks.json'} <= set(ignored)
    assert 'Nothing applies this automatically' in (config / 'README.md').read_text()


def test_k3s_keeps_its_own_issuer_after_an_extra_one():
    """contabo-k3s: an extra issuer signs first, k3s's own stays accepted, and the committed list starts empty."""
    inventory = (ROOT / 'contabo-k3s/terraform/inventory.tf').read_text()
    assert '"--kube-apiserver-arg=service-account-issuer=https://kubernetes.default.svc.cluster.local"' in inventory
    tfvars = (ROOT / 'contabo-k3s/terraform/service-account-issuers.auto.tfvars').read_text()
    assert 'service_account_issuers = []' in tfvars
