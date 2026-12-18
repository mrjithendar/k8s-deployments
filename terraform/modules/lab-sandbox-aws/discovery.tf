# Where AWS reads the k3s service-account issuer (KAN-208, moks-cms D-413), when var.oidc_jwks is set.
#
# STS checks a web identity token against its issuer's discovery document and JWKS, fetched over HTTPS from the
# internet. The cluster's API server is not public, and jithendar.com sits behind Cloudflare's bot checks, so the two
# documents live here instead: a bucket that serves exactly these two public files and nothing else. They hold public
# keys only (the variable refuses private key fields); the signing key never leaves the k3s server. When the server's
# signing key changes (a reinstalled server), update var.oidc_jwks and apply again, or the broker's tokens are refused.

data "aws_region" "this" {}

locals {
  host_discovery   = var.oidc_jwks != null
  discovery_bucket = "moks-lab-oidc-${local.account}"
  # Virtual-hosted S3 URL: AWS's own certificate, so no thumbprint is needed (var.oidc_thumbprints stays empty).
  discovery_issuer = "https://${local.discovery_bucket}.s3.${data.aws_region.this.region}.amazonaws.com"
  issuer_url       = local.host_discovery ? local.discovery_issuer : var.oidc_issuer_url
  discovery_document = jsonencode({
    issuer                                = local.discovery_issuer
    jwks_uri                              = "${local.discovery_issuer}/openid/v1/jwks"
    response_types_supported              = ["id_token"]
    subject_types_supported               = ["public"]
    id_token_signing_alg_values_supported = ["RS256"]
  })
}

resource "aws_s3_bucket" "discovery" {
  #checkov:skip=CKV_AWS_18:two public, static documents; access logs would need a second bucket
  #checkov:skip=CKV_AWS_21:the documents are regenerated from var.oidc_jwks on every apply; Terraform is their history
  #checkov:skip=CKV_AWS_144:public keys, rebuilt from Terraform; no replica needed
  #checkov:skip=CKV_AWS_145:public documents; SSE-S3 is enough and STS must read them anonymously
  #checkov:skip=CKV2_AWS_61:two fixed objects, overwritten in place; nothing to expire
  #checkov:skip=CKV2_AWS_62:nothing consumes events from this bucket
  #checkov:skip=CKV2_AWS_6:public access is limited by the policy to the two documents
  count         = local.host_discovery ? 1 : 0
  bucket        = local.discovery_bucket
  force_destroy = true # holds only the two documents below, which Terraform recreates
  tags          = local.tags
}

resource "aws_s3_bucket_ownership_controls" "discovery" {
  count  = local.host_discovery ? 1 : 0
  bucket = aws_s3_bucket.discovery[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "discovery" {
  count  = local.host_discovery ? 1 : 0
  bucket = aws_s3_bucket.discovery[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# ACLs stay blocked; only the bucket policy below may make objects public, and it names the two documents.
resource "aws_s3_bucket_public_access_block" "discovery" {
  #checkov:skip=CKV_AWS_54:the bucket policy must be public so STS can read the documents
  #checkov:skip=CKV_AWS_56:the bucket policy must be public so STS can read the documents
  count                   = local.host_discovery ? 1 : 0
  bucket                  = aws_s3_bucket.discovery[0].id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = false
  restrict_public_buckets = false
}

data "aws_iam_policy_document" "discovery" {
  count = local.host_discovery ? 1 : 0
  statement {
    sid     = "ReadIssuerDocuments"
    effect  = "Allow"
    actions = ["s3:GetObject"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    resources = [
      "${aws_s3_bucket.discovery[0].arn}/.well-known/openid-configuration",
      "${aws_s3_bucket.discovery[0].arn}/openid/v1/jwks",
    ]
  }
  statement {
    sid     = "TlsOnly"
    effect  = "Deny"
    actions = ["s3:*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    resources = [aws_s3_bucket.discovery[0].arn, "${aws_s3_bucket.discovery[0].arn}/*"]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "discovery" {
  count  = local.host_discovery ? 1 : 0
  bucket = aws_s3_bucket.discovery[0].id
  policy = data.aws_iam_policy_document.discovery[0].json
  # The account's own public access block may refuse a public policy until this bucket's block allows it.
  depends_on = [aws_s3_bucket_public_access_block.discovery]
}

resource "aws_s3_object" "discovery" {
  count         = local.host_discovery ? 1 : 0
  bucket        = aws_s3_bucket.discovery[0].id
  key           = ".well-known/openid-configuration"
  content       = local.discovery_document
  content_type  = "application/json"
  cache_control = "max-age=300"
  depends_on    = [aws_s3_bucket_ownership_controls.discovery, aws_s3_bucket_server_side_encryption_configuration.discovery]
}

resource "aws_s3_object" "jwks" {
  count         = local.host_discovery ? 1 : 0
  bucket        = aws_s3_bucket.discovery[0].id
  key           = "openid/v1/jwks"
  content       = jsonencode(jsondecode(var.oidc_jwks))
  content_type  = "application/json"
  cache_control = "max-age=300"
  depends_on    = [aws_s3_bucket_ownership_controls.discovery, aws_s3_bucket_server_side_encryption_configuration.discovery]
}
