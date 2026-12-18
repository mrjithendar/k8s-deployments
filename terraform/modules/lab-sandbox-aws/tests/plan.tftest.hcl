# Plan-only checks of the lab-sandbox-aws module (KAN-188 WS4 item 21). No AWS account and no credentials: the provider
# is told not to call AWS, and the one data source that would (the caller's account) is overridden. Nothing is applied.
# Run: terraform init -backend=false && terraform test   (from terraform/modules/lab-sandbox-aws)

provider "aws" {
  region                      = "eu-central-1"
  access_key                  = "plan-only"
  secret_key                  = "plan-only"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

override_data {
  target = data.aws_caller_identity.this
  values = { account_id = "111111111111" }
}

variables {
  oidc_issuer_url = "https://k3s-oidc.example.com"
  broker_subject  = "system:serviceaccount:jithendar:lab-cloud-broker"
  cleanup_subject = "system:serviceaccount:jithendar:lab-cloud-cleanup"
  regions         = ["eu-central-1"]
}

run "defaults_plan" {
  command = plan

  assert {
    condition     = aws_iam_role.broker.max_session_duration == 3600
    error_message = "Broker sessions must last at most one hour."
  }
  assert {
    condition     = aws_lambda_function.sweeper.reserved_concurrent_executions == -1
    error_message = "By default the sweeper reserves no concurrency (a new account's quota of 10 cannot spare any)."
  }
  assert {
    condition     = aws_lambda_function.sweeper.environment[0].variables["DRY_RUN"] == "false"
    error_message = "The sweeper deletes by default; dry run is opt-in."
  }
  assert {
    condition     = aws_lambda_function.sweeper.environment[0].variables["REGIONS"] == "eu-central-1"
    error_message = "The sweeper must cover exactly the allowed regions."
  }
  assert {
    condition     = aws_s3_bucket.state.bucket == "moks-lab-tfstate-111111111111" && aws_s3_bucket.state.force_destroy == false
    error_message = "State bucket is named per account and never force-destroyed."
  }
  assert {
    condition     = aws_scheduler_schedule.sweeper.schedule_expression == "rate(15 minutes)"
    error_message = "The sweeper runs every 15 minutes by default."
  }
  assert {
    condition     = !contains(keys(aws_iam_role.broker.tags_all), "moks:owner") && !contains(keys(aws_lambda_function.sweeper.tags_all), "moks:owner")
    error_message = "The module's own resources never carry moks:owner, so cleanup can never delete them."
  }
}

run "dry_run_and_concurrency_are_settable" {
  command = plan
  variables {
    sweeper_dry_run              = true
    sweeper_reserved_concurrency = 1
  }
  assert {
    condition     = aws_lambda_function.sweeper.environment[0].variables["DRY_RUN"] == "true" && aws_lambda_function.sweeper.reserved_concurrent_executions == 1
    error_message = "Dry run and reserved concurrency follow their variables."
  }
}

run "rejects_non_https_issuer" {
  command = plan
  variables {
    oidc_issuer_url = "http://k3s-oidc.example.com"
  }
  expect_failures = [var.oidc_issuer_url]
}

run "rejects_a_wildcard_subject" {
  command = plan
  variables {
    broker_subject = "system:serviceaccount:jithendar:*"
  }
  expect_failures = [var.broker_subject]
}

run "rejects_empty_regions" {
  command = plan
  variables {
    regions = []
  }
  expect_failures = [var.regions]
}

run "no_discovery_bucket_with_an_issuer_url" {
  command = plan
  assert {
    condition     = length(aws_s3_bucket.discovery) == 0 && output.oidc_issuer_url == "https://k3s-oidc.example.com"
    error_message = "With oidc_issuer_url the module hosts no discovery documents and trusts that issuer."
  }
}

run "hosts_discovery_documents_with_jwks" {
  command = plan
  variables {
    oidc_issuer_url = null
    oidc_jwks       = "{\"keys\":[{\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"kid\":\"k1\",\"n\":\"AQAB\",\"e\":\"AQAB\"}]}"
  }
  assert {
    condition     = output.oidc_issuer_url == "https://moks-lab-oidc-111111111111.s3.eu-central-1.amazonaws.com" && aws_iam_openid_connect_provider.k3s.url == output.oidc_issuer_url
    error_message = "With oidc_jwks the issuer is the discovery bucket's URL, and the OIDC provider trusts it."
  }
  assert {
    condition     = jsondecode(aws_s3_object.discovery[0].content).issuer == output.oidc_issuer_url && jsondecode(aws_s3_object.discovery[0].content).jwks_uri == "${output.oidc_issuer_url}/openid/v1/jwks"
    error_message = "The discovery document names the bucket as issuer and its JWKS beside it."
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.discovery[0].block_public_acls && aws_s3_bucket_public_access_block.discovery[0].ignore_public_acls
    error_message = "Public ACLs stay blocked; only the bucket policy makes the two documents readable."
  }
  assert {
    condition     = jsondecode(aws_s3_object.jwks[0].content).keys[0].kid == "k1"
    error_message = "The JWKS object holds the keys given."
  }
}

run "rejects_both_issuer_and_jwks" {
  command = plan
  variables {
    oidc_jwks = "{\"keys\":[{\"kty\":\"RSA\",\"n\":\"AQAB\",\"e\":\"AQAB\"}]}"
  }
  expect_failures = [var.oidc_issuer_url]
}

run "rejects_neither_issuer_nor_jwks" {
  command = plan
  variables {
    oidc_issuer_url = null
  }
  expect_failures = [var.oidc_issuer_url]
}

run "rejects_a_private_key_in_jwks" {
  command = plan
  variables {
    oidc_issuer_url = null
    oidc_jwks       = "{\"keys\":[{\"kty\":\"RSA\",\"n\":\"AQAB\",\"e\":\"AQAB\",\"d\":\"secret\"}]}"
  }
  expect_failures = [var.oidc_jwks]
}
