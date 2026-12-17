# lab-sandbox-aws

The AWS side of one MOKS-CMS Lab sandbox account (Jira KAN-208 and KAN-210; moks-cms decisions D-413 and D-415).

**Not applied by anything in this repository.** It creates IAM roles and a scheduled Lambda in a real AWS account, so
the owner applies it by hand, once per sandbox account, after review. Never apply it in a production account.

| Resource | What it is for |
| --- | --- |
| `aws_iam_openid_connect_provider.k3s` | Trusts the k3s service-account issuer, so no long-lived AWS keys exist. |
| `moks-lab-broker` | Assumable only by the broker's service account (`broker_subject`), for at most an hour. Lambda and logs in `regions`, roles named `moks-lab-*` that carry `moks-lab-boundary` and only Lambda's basic execution policy; never users, keys, policy edits, public endpoints or role chaining. The CMS narrows it further per experiment with a session policy. |
| `moks-lab-boundary` | Permissions boundary for every role an experiment creates: write its own logs, nothing else. |
| `moks-lab-cleanup` | Separate role for the CMS reconciler (`cleanup_subject`): list resources, delete only those tagged `moks:owner=moks-lab`. Keeps working while provisioning is off. |
| `moks-lab-tfstate-<account>` | Terraform state of experiments (moks-cms D-418): one key per experiment under `experiments/<id>/terraform.tfstate`, S3 native lock file beside it. Versioned, encrypted (SSE-S3, or `state_kms_key_arn`), public access blocked, bucket-owner objects only, TLS only, never force-destroyed. The broker may read and write `experiments/*` only and can never change or delete the bucket or old versions; the CMS session policy narrows it to one experiment. |
| `moks-lab-sweeper` | Lambda on an EventBridge Scheduler schedule (`sweep_schedule`) that deletes fully tagged, expired Lab resources with the same rule as the CMS (`sweeper/sweeper.py`), even when K3s and the CMS are down. Its own resources carry no Lab tag, so it never deletes itself. |

## Apply (owner only)

```hcl
module "lab_sandbox" {
  source          = "../../terraform/modules/lab-sandbox-aws"
  oidc_issuer_url = "https://<public k3s service-account issuer>"
  broker_subject  = "system:serviceaccount:<namespace>:<broker service account>"
  cleanup_subject = "system:serviceaccount:<namespace>:<reconciler service account>"
  regions         = ["eu-central-1"]
}
```

Then register the account in moks-cms (Settings → AI & SEO → Lab → Cloud accounts) with `broker_role_arn` as its trust
reference, add it to the sandbox registry by pull request, and run the connection test. Credentials stay off until
`LAB_CLOUD_CREDENTIALS=on`, and provisioning until the kill switch and `LAB_CLOUD_PROVISIONING=on`.

## Rollback

`terraform destroy` in the sandbox account after the CMS reconciler shows no unresolved Lab resources and every
experiment run is verified clean (moks-cms D-418). Destroying first leaves expired resources without a sweeper. The
state bucket is never force-destroyed: empty it by hand only once nothing is left to clean up, or keep it.

## Checks (no AWS access)

- `tests/test_lab_sandbox_aws.py` (repository pytest): policy shape and the sweeper's decisions on fixtures.
- `tests/plan.tftest.hcl` (`terraform init -backend=false && terraform test` here): plan-only runs with a provider told
  not to call AWS, defaults, dry run and the variable validations.
- `.checkov.yaml`: checkov scan; every skip carries its reason.
- `.github/workflows/check-lab-sandbox-aws.yml` runs fmt, validate, test and checkov on every pull request that touches
  this module. It has no AWS credentials and never plans against or applies to AWS.

## Scope (KAN-188 WS4)

- Lambda and Logs actions name only `moks-lab-*` functions and `/aws/lambda/moks-lab-*` log groups, in `regions`.
  Only list and account-settings reads use `*`.
- Every function, log group and role an experiment creates must carry `moks:owner=moks-lab` in the create call itself
  (`TagOnCreate`), so cleanup can always find it.
- The broker can read a role's inline policies and instance profiles, which Terraform needs before it deletes a role.
- The sweeper reads `moks-lab-*` roles from IAM directly (IAM is global; the regional tagging API may not list them),
  decides each ARN once, and with `sweeper_dry_run = true` only logs what it would delete.
- `sweeper_reserved_concurrency` defaults to none: a new account's Lambda concurrency quota (10) cannot reserve any.
  Set it to 1 once the quota is raised.
