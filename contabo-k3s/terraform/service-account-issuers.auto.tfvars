# Extra service-account issuers for the k3s server (KAN-208, KAN-188 WS4). Empty: nothing changes.
#
# For the AWS Lab sandbox: apply terraform/lab-sandbox (README there) once, put its oidc_issuer_url output here, and run
# "Create Contabo k3s" with scope "cluster only" to restart the k3s server with it. k3s's own issuer stays listed after
# it. Takes effect for tokens issued after the restart; pods pick up a new token within the hour.
service_account_issuers = []
