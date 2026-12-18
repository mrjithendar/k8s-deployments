# lab-sandbox

The AWS sandbox account for MOKS-CMS Lab cloud experiments (Jira KAN-208, KAN-210; KAN-188 WS4 items 20-23), built
from [`../modules/lab-sandbox-aws`](../modules/lab-sandbox-aws/README.md) and filled in for this cluster.

**Nothing applies this automatically, and nothing here spends money until the owner applies it.** It is prepared so
that, when Lab work needs AWS, the owner can apply it in a few steps. Since moks-cms D-444 (2026-12-18) Lab dispatch
is paused and the desktop on worker-4 is the only Lab, so nothing uses the account yet.

## What it creates

- `moks-lab-oidc-<account>`: a public-read bucket with exactly two files, the k3s issuer's discovery document and its
  public keys. AWS reads them to check the broker's tokens: the API server is not public, and jithendar.com is behind
  Cloudflare's bot checks. Public keys only.
- The module's roles (broker, cleanup, boundary), state bucket and sweeper Lambda. The sweeper starts in dry run here.
- `moks-lab-sandbox-monthly`: a monthly budget that mails at 80% of `monthly_budget_usd` (default 10 USD) spent and
  when the forecast passes it, if `budget_email` is given. It only warns.

## Owner steps, in order

1. **A sandbox AWS account** that holds nothing else, never a production one. Your credentials for it in your shell
   (an administrator of that account), for example through IAM Identity Center.
2. **The cluster's public keys**, with a kubeconfig for the cluster (`contabo-k3s/download-kubeconfig.sh`):

   ```sh
   kubectl get --raw /openid/v1/jwks > terraform/lab-sandbox/k3s-jwks.json
   ```

3. **Apply** (plan first and read it; it lists only IAM, S3, Lambda, Scheduler and Budgets resources):

   ```sh
   cd terraform/lab-sandbox
   terraform init
   terraform plan -var budget_email=<your address>
   terraform apply -var budget_email=<your address>
   ```

   Keep `terraform.tfstate` safe and out of Git (it is in `.gitignore`).
4. **The issuer on k3s**: put the `oidc_issuer_url` output in
   `contabo-k3s/terraform/service-account-issuers.auto.tfvars` by pull request, then run "Create Contabo k3s" with
   scope "cluster only". The k3s server restarts with that issuer signing new tokens and its own issuer still
   accepted. A "cluster only" run also runs the worker jobs on every worker, worker-3 included.
5. **The CMS side** (jithendar.com, separate pull request): the `lab-cloud-broker` service account, its projected
   token for audience `sts.amazonaws.com`, the same public keys as `LAB_CLOUD_OIDC_JWKS_FILE`, and
   `LAB_CLOUD_OIDC_ISSUER` / `LAB_CLOUD_OIDC_SUBJECT`. `LAB_CLOUD_CREDENTIALS` and `LAB_CLOUD_PROVISIONING` stay off.
6. **Register and test** in moks-cms: Settings, AI & SEO, Lab, Cloud accounts, with `broker_role_arn`; press Test
   connection. Turning credentials or provisioning on is a separate decision.
7. After a day of sweeper logs that look right, set `sweeper_dry_run = false` and apply again.

## Keys change

If the k3s server is reinstalled, its signing key changes: repeat step 2 and apply again, or AWS refuses the broker's
tokens (moks-cms alert `LabCloudTrustMissing`).

## Rollback

Empty `service-account-issuers.auto.tfvars` and run "cluster only" (k3s goes back to its own issuer), then
`terraform destroy` here once the CMS reconciler shows no Lab resources left (module README, "Rollback"). The state
bucket is never force-destroyed.
