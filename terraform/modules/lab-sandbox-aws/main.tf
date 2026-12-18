# The sandbox account's side of Lab cloud experiments (moks-cms D-413, D-415):
# - the k3s issuer as an OIDC identity provider (its discovery document and keys optionally hosted here, discovery.tf);
# - moks-lab-broker, assumable only by the broker's service account, through which the CMS issues one-hour sessions
#   (the session policy in moks-cms src/lib/lab-cloud/broker.ts narrows it further per experiment);
# - moks-lab-boundary, the permissions boundary every role an experiment creates must carry;
# - moks-lab-cleanup, a separate role for the CMS reconciler that can only list and delete Lab-owned resources;
# - moks-lab-sweeper, a Lambda on a schedule that deletes expired Lab resources even when K3s and the CMS are down;
# - moks-lab-tfstate-<account>, the encrypted, versioned Terraform state bucket, one key per experiment (D-418).
# Nothing here grants access to anything outside the moks:owner=moks-lab tag or the moks-lab-* names.

data "aws_caller_identity" "this" {}
data "aws_partition" "this" {}

locals {
  account   = data.aws_caller_identity.this.account_id
  partition = data.aws_partition.this.partition
  issuer    = trimprefix(local.issuer_url, "https://")
  owner_tag = { key = "moks:owner", value = "moks-lab" }
  lab_roles = "arn:${local.partition}:iam::${local.account}:role/moks-lab-*"
  # Experiment functions and their log groups: the names moks-cms generates (moks-lab-<experiment>-<memory>-<runtime>).
  lab_functions  = "arn:${local.partition}:lambda:*:${local.account}:function:moks-lab-*"
  lab_log_groups = "arn:${local.partition}:logs:*:${local.account}:log-group:/aws/lambda/moks-lab-*"
  read_only_account_wide = [
    "lambda:ListFunctions", "lambda:GetAccountSettings", "logs:DescribeLogGroups", "tag:GetResources",
  ]
  tagged_creates = ["lambda:CreateFunction", "logs:CreateLogGroup", "iam:CreateRole"]
  boundary       = "arn:${local.partition}:iam::${local.account}:policy/moks-lab-boundary"
  basic_exec     = "arn:${local.partition}:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
  # Never allowed to the broker, whatever its session policy says (mirrors NeverEscalate in broker.ts).
  never = [
    "iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:UpdateAssumeRolePolicy",
    "iam:AttachUserPolicy", "iam:PutUserPolicy", "iam:PutRolePolicy", "iam:PutRolePermissionsBoundary",
    "iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy", "iam:CreatePolicyVersion", "iam:CreateOpenIDConnectProvider",
    "iam:CreateSAMLProvider", "organizations:*", "account:*", "sts:AssumeRole",
  ]
  tags = { "moks:managed-by" = "k8s-deployments/terraform/modules/lab-sandbox-aws" }
  # Remote state (moks-cms D-418, stateBackend()): key experiments/<id>/terraform.tfstate, S3 native lock file beside it.
  state_bucket  = "moks-lab-tfstate-${local.account}"
  state_objects = "arn:${local.partition}:s3:::${local.state_bucket}/experiments/*"
}

resource "aws_iam_openid_connect_provider" "k3s" {
  url             = local.issuer_url
  client_id_list  = [var.oidc_audience]
  thumbprint_list = var.oidc_thumbprints
  tags            = local.tags
  # With oidc_jwks, STS reads the issuer's keys from the discovery bucket (discovery.tf): publish them first.
  depends_on = [aws_s3_object.discovery, aws_s3_object.jwks, aws_s3_bucket_policy.discovery]
}

data "aws_iam_policy_document" "broker_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.k3s.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer}:aud"
      values   = [var.oidc_audience]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer}:sub"
      values   = [var.broker_subject]
    }
  }
}

resource "aws_iam_role" "broker" {
  name                 = "moks-lab-broker"
  description          = "MOKS-CMS Lab broker: one-hour experiment sessions (D-413)."
  assume_role_policy   = data.aws_iam_policy_document.broker_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

data "aws_iam_policy_document" "broker" {
  # Lambda and Logs only on moks-lab-* names, only in the allowed regions (KAN-188 WS4 item 21).
  statement {
    sid     = "ExperimentInRegion"
    effect  = "Allow"
    actions = ["lambda:*", "logs:*"]
    resources = [
      local.lab_functions, "${local.lab_functions}:*", local.lab_log_groups, "${local.lab_log_groups}:*",
    ]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = var.regions
    }
  }
  # Calls AWS only authorises on "*": listing and reading account settings, never a change.
  statement {
    sid       = "ReadOnlyAccountWide"
    effect    = "Allow"
    actions   = local.read_only_account_wide
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = var.regions
    }
  }
  statement {
    sid       = "Identity"
    effect    = "Allow"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }
  statement {
    sid    = "LabRolesOnly"
    effect = "Allow"
    actions = [
      "iam:GetRole", "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags", "iam:DeleteRole", "iam:DetachRolePolicy",
      "iam:ListAttachedRolePolicies", "iam:ListRolePolicies", "iam:ListInstanceProfilesForRole",
    ]
    resources = [local.lab_roles]
  }
  # Everything an experiment creates carries moks:owner=moks-lab from the first call, so the reconciler and the sweeper
  # can always find it (tag on create; D-415). Terraform's AWS provider sends the tags in the create call itself.
  statement {
    sid       = "TagOnCreate"
    effect    = "Deny"
    actions   = local.tagged_creates
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestTag/${local.owner_tag.key}"
      values   = [local.owner_tag.value]
    }
  }
  statement {
    sid       = "LabRolesWithBoundary"
    effect    = "Allow"
    actions   = ["iam:CreateRole"]
    resources = [local.lab_roles]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.boundary]
    }
  }
  statement {
    sid       = "LambdaBasicExecutionOnly"
    effect    = "Allow"
    actions   = ["iam:AttachRolePolicy"]
    resources = [local.lab_roles]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [local.basic_exec]
    }
  }
  statement {
    sid       = "PassToLambdaOnly"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [local.lab_roles]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["lambda.amazonaws.com"]
    }
  }
  statement {
    sid       = "NoPublicFunctionUrl"
    effect    = "Deny"
    actions   = ["lambda:CreateFunctionUrlConfig", "lambda:UpdateFunctionUrlConfig"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "lambda:FunctionUrlAuthType"
      values   = ["NONE"]
    }
  }
  statement {
    sid       = "NoPublicInvoke"
    effect    = "Deny"
    actions   = ["lambda:AddPermission"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "lambda:Principal"
      values   = ["*"]
    }
  }
  # Terraform state of experiments only; the CMS session policy narrows it to experiments/<one id>/*.
  statement {
    sid       = "ExperimentStateObjects"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [local.state_objects]
  }
  statement {
    sid       = "ExperimentStateList"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["experiments/*"]
    }
  }
  statement {
    sid       = "NeverEscalate"
    effect    = "Deny"
    actions   = local.never
    resources = ["*"]
  }
  statement {
    sid       = "NeverTouchStateBucket"
    effect    = "Deny"
    actions   = ["s3:DeleteBucket", "s3:PutBucket*", "s3:DeleteBucketPolicy", "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration", "s3:PutReplicationConfiguration", "s3:DeleteObjectVersion"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
  }
  statement {
    sid     = "NeverTouchThisModule"
    effect  = "Deny"
    actions = ["iam:*", "lambda:*", "scheduler:*"]
    resources = [
      aws_iam_role.broker.arn, aws_iam_role.cleanup.arn, aws_iam_role.sweeper.arn, aws_iam_role.scheduler.arn,
      aws_iam_policy.boundary.arn, aws_lambda_function.sweeper.arn, aws_iam_openid_connect_provider.k3s.arn,
    ]
  }
}

resource "aws_iam_role_policy" "broker" {
  name   = "moks-lab-broker"
  role   = aws_iam_role.broker.id
  policy = data.aws_iam_policy_document.broker.json
}

# What an experiment's own Lambda role can ever do: write its logs. Nothing else, whatever is attached to it.
data "aws_iam_policy_document" "boundary" {
  statement {
    sid       = "LogsOnly"
    effect    = "Allow"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:${local.partition}:logs:*:${local.account}:log-group:/aws/lambda/moks-lab-*"]
  }
}

resource "aws_iam_policy" "boundary" {
  name        = "moks-lab-boundary"
  description = "Permissions boundary for roles created by Lab experiments (D-413): logs only."
  policy      = data.aws_iam_policy_document.boundary.json
  tags        = local.tags
}

# Cleanup: separate from the broker, so cleanup keeps working while provisioning is off or the broker is revoked.
data "aws_iam_policy_document" "cleanup_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.k3s.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer}:aud"
      values   = [var.oidc_audience]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer}:sub"
      values   = [var.cleanup_subject]
    }
  }
}

resource "aws_iam_role" "cleanup" {
  name                 = "moks-lab-cleanup"
  description          = "MOKS-CMS Lab reconciler: list and delete Lab-owned resources only (D-415)."
  assume_role_policy   = data.aws_iam_policy_document.cleanup_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

# Shared by the reconciler and the sweeper: list everything, delete only what carries moks:owner=moks-lab.
data "aws_iam_policy_document" "delete_lab_owned" {
  statement {
    sid       = "List"
    effect    = "Allow"
    actions   = ["tag:GetResources", "iam:ListRoles"]
    resources = ["*"]
  }
  statement {
    sid       = "ReadLabResources"
    effect    = "Allow"
    actions   = ["iam:ListRoleTags", "iam:ListAttachedRolePolicies", "lambda:ListFunctionUrlConfigs"]
    resources = [local.lab_functions, local.lab_roles]
  }
  statement {
    sid       = "DeleteLabOwnedOnly"
    effect    = "Allow"
    actions   = ["lambda:DeleteFunction", "lambda:DeleteFunctionUrlConfig", "logs:DeleteLogGroup", "iam:DetachRolePolicy", "iam:DeleteRole"]
    resources = [local.lab_functions, local.lab_log_groups, "${local.lab_log_groups}:*", local.lab_roles]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.owner_tag.key}"
      values   = [local.owner_tag.value]
    }
  }
  statement {
    sid       = "NeverEscalate"
    effect    = "Deny"
    actions   = concat(local.never, ["iam:Create*", "iam:Put*", "iam:Attach*", "iam:PassRole", "lambda:Create*", "lambda:Update*", "lambda:AddPermission", "lambda:InvokeFunction"])
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "cleanup" {
  name   = "moks-lab-cleanup"
  role   = aws_iam_role.cleanup.id
  policy = data.aws_iam_policy_document.delete_lab_owned.json
}

# The cloud-side sweeper (D-415): runs in the account itself, needs nothing from K3s or the CMS. Its own resources
# carry no moks:owner tag, so it can never delete itself.
data "aws_iam_policy_document" "lambda_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "sweeper" {
  name               = "moks-lab-sweeper"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "sweeper" {
  name   = "moks-lab-sweeper"
  role   = aws_iam_role.sweeper.id
  policy = data.aws_iam_policy_document.delete_lab_owned.json
}

resource "aws_iam_role_policy_attachment" "sweeper_logs" {
  role       = aws_iam_role.sweeper.name
  policy_arn = local.basic_exec
}

data "archive_file" "sweeper" {
  type        = "zip"
  source_file = "${path.module}/sweeper/sweeper.py"
  output_path = "${path.module}/.build/sweeper.zip"
}

resource "aws_lambda_function" "sweeper" {
  function_name                  = "moks-lab-sweeper"
  description                    = "Deletes expired, fully tagged Lab resources (moks-cms D-415). Mirrors cloudSideSweep()."
  role                           = aws_iam_role.sweeper.arn
  runtime                        = "python3.13"
  handler                        = "sweeper.handler"
  filename                       = data.archive_file.sweeper.output_path
  source_code_hash               = data.archive_file.sweeper.output_base64sha256
  timeout                        = 300
  memory_size                    = 128
  reserved_concurrent_executions = var.sweeper_reserved_concurrency
  environment {
    variables = { REGIONS = join(",", var.regions), DRY_RUN = var.sweeper_dry_run ? "true" : "false" }
  }
  tags = local.tags
}

data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "moks-lab-sweeper-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "scheduler" {
  name = "invoke-sweeper"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.sweeper.arn }]
  })
}

resource "aws_scheduler_schedule" "sweeper" {
  name                = "moks-lab-sweeper"
  schedule_expression = var.sweep_schedule
  flexible_time_window {
    mode = "OFF"
  }
  target {
    arn      = aws_lambda_function.sweeper.arn
    role_arn = aws_iam_role.scheduler.arn
  }
}

# Terraform state of Lab experiments (moks-cms D-418). Encrypted, versioned, private, TLS only. Never force-destroyed:
# rollback keeps state and locks until the CMS has verified every experiment's cleanup.
resource "aws_s3_bucket" "state" {
  bucket        = local.state_bucket
  force_destroy = false
  tags          = local.tags
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.state_kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.state_kms_key_arn
    }
    bucket_key_enabled = var.state_kms_key_arn != null
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket     = aws_s3_bucket.state.id
  depends_on = [aws_s3_bucket_versioning.state]
  rule {
    id     = "old-state-versions"
    status = "Enabled"
    filter {
      prefix = "experiments/"
    }
    noncurrent_version_expiration {
      noncurrent_days = var.state_noncurrent_days
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "state" {
  statement {
    sid       = "TlsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}
