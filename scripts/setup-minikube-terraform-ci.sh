#!/usr/bin/env bash
# One-time per cluster: gives .github/workflows/create-mk-infrastructure.yml access to a cluster and to its Terraform
# state (minikube-infrastructure/README.md, "Clusters").
#   1. applies minikube-infrastructure/ci/github-terraform-serviceaccount.yaml (cluster-admin ServiceAccount + token);
#   2. checks that a kubeconfig made the way the workflow makes it can do what the releases need;
#   3. stores what the workflow needs in the GitHub environment named after the cluster (deployable from master only):
#        mk4           MK4_TERRAFORM_TOKEN          environment secret (mk4)    ServiceAccount token
#                      MK4_API_SERVER, MK4_CA_DATA  repository variables        API URL and base64 CA of the context
#        contabo-k3s   CONTABO_K8S_TERRAFORM_TOKEN, CONTABO_K8S_API_SERVER, CONTABO_K8S_CA_DATA
#                                                   environment secrets (contabo-k3s; the address stays out of the
#                                                   public run logs). The workflow reaches this API through SSH with the
#                                                   environment's SSH_PRIVATE_KEY (contabo-k3s/README.md).
#      and for both  MK4_TERRAFORM_ROLE_ARN         repository variable         AWS role github-tools-minikube-terraform
# It does NOT set MINIKUBE_TERRAFORM_APPLY (the apply job's switch) or PLATFORM_PUSH_CLUSTER (which cluster a push to
# master applies to; mk4 when unset): set those yourself.
#
#   scripts/setup-minikube-terraform-ci.sh                               # mk4: everything above
#   KUBE_CONTEXT=contabo-k3s scripts/setup-minikube-terraform-ci.sh      # the Contabo cluster
#   SKIP_GH=1 scripts/setup-minikube-terraform-ci.sh                     # only apply and test; set the GitHub values yourself
#   ROTATE=1 scripts/setup-minikube-terraform-ci.sh                      # replace the token (the old one stops working)
#
# The token goes straight into `gh secret set` (stdin) and is never printed.
# Needs: kubectl with cluster-admin on the context; AWS CLI (to read the role ARN); gh signed in with admin on the
# repository (unless SKIP_GH=1). The AWS role exists once tools/infrastructure/github-minikube-terraform.tf is applied.
set -euo pipefail

REPO="${GITHUB_REPO:-mrjithendar/k8s-deployments}"
CONTEXT="${KUBE_CONTEXT:-mk4}"
NS="kube-system"
SA="github-minikube-terraform"
ROLE="github-tools-minikube-terraform"
MANIFEST="minikube-infrastructure/ci/github-terraform-serviceaccount.yaml"
k() { kubectl --context "$CONTEXT" "$@"; }

case "$CONTEXT" in
  mk4)         ENVIRONMENT=mk4         PREFIX=MK4_ ;;
  contabo-k3s) ENVIRONMENT=contabo-k3s PREFIX=CONTABO_K8S_ ;;
  *) echo "KUBE_CONTEXT is mk4 or contabo-k3s (a cluster of minikube-infrastructure/vars/)." >&2; exit 2 ;;
esac

cd "$(dirname -- "${BASH_SOURCE[0]}")/.."

API_SERVER="$(kubectl config view --raw --minify --context "$CONTEXT" -o jsonpath='{.clusters[0].cluster.server}')"
CA_DATA="$(kubectl config view --raw --minify --context "$CONTEXT" -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
[[ -n "$CA_DATA" ]] || CA_DATA="$(base64 < "$(kubectl config view --raw --minify --context "$CONTEXT" -o jsonpath='{.clusters[0].cluster.certificate-authority}')" | tr -d '\n')"
[[ -n "$API_SERVER" && -n "$CA_DATA" ]] || { echo "Could not read server/CA of context $CONTEXT." >&2; exit 1; }
case "$API_SERVER" in
  *127.0.0.1*|*localhost*|*192.168.*) echo "Context $CONTEXT points at $API_SERVER, which GitHub's runners cannot reach. Use the cluster's public API (https://<control-plane IP>:6443)." >&2; exit 1 ;;
esac

echo "→ Cluster $CONTEXT ($API_SERVER), ServiceAccount $NS/$SA, repository $REPO, environment $ENVIRONMENT"
if [[ "${ROTATE:-0}" == "1" ]]; then
  echo "→ Deleting the old token"
  k -n "$NS" delete secret "$SA-token" --ignore-not-found
fi

echo "→ Applying $MANIFEST"
k apply -f "$MANIFEST"

echo "→ Waiting for the token"
TOKEN=""
for _ in $(seq 1 20); do
  TOKEN="$(k -n "$NS" get secret "$SA-token" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)"
  [[ -n "$TOKEN" ]] && break
  sleep 1
done
[[ -n "$TOKEN" ]] || { echo "Token was not issued for $NS/$SA-token." >&2; exit 1; }

# A kubeconfig like the workflow's ("Kubeconfig" step), checked for what the releases need. From here the API is
# reached directly (your address is in ADMIN_CIDRS); the workflow tunnels to the same API on contabo-k3s.
echo "→ Testing a kubeconfig made from these values"
KCFG="$(mktemp)"
trap 'rm -f "$KCFG"' EXIT
cat > "$KCFG" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: $CONTEXT
  cluster:
    server: $API_SERVER
    certificate-authority-data: $CA_DATA
users:
- name: $SA
  user:
    token: $TOKEN
contexts:
- name: $CONTEXT
  context:
    cluster: $CONTEXT
    user: $SA
current-context: $CONTEXT
EOF
for verb in "create customresourcedefinitions.apiextensions.k8s.io" "escalate clusterroles.rbac.authorization.k8s.io" \
            "patch deployments -n kube-system" "create secrets -n istio-system" "patch ingresses.networking.k8s.io -n monitoring"; do
  # shellcheck disable=SC2086
  [[ "$(kubectl --kubeconfig "$KCFG" auth can-i $verb)" == yes ]] || { echo "The kubeconfig cannot '$verb'." >&2; exit 1; }
done

ROLE_ARN="$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null || true)"
[[ "$ROLE_ARN" == arn:aws:iam::* ]] \
  || { echo "AWS role $ROLE not found. Apply infrastructure/github-minikube-terraform.tf in the tools repository first (merge it to tools master)." >&2; exit 1; }

if [[ "${SKIP_GH:-0}" == "1" ]]; then
  if [[ "$CONTEXT" == mk4 ]]; then where="Repository variables  MK4_API_SERVER = $API_SERVER, MK4_CA_DATA = (kubectl config view --raw --minify --context mk4)"
  else where="Environment $ENVIRONMENT secrets  ${PREFIX}API_SERVER = $API_SERVER, ${PREFIX}CA_DATA = (kubectl config view --raw --minify --context $CONTEXT)"; fi
  cat <<OUT
Done. In $REPO → Settings:
  Environment $ENVIRONMENT (deployment branches: selected, "master") secret ${PREFIX}TERRAFORM_TOKEN
    = copy with: kubectl --context $CONTEXT -n $NS get secret $SA-token -o jsonpath='{.data.token}' | base64 -d | pbcopy
  $where
  Repository variable   MK4_TERRAFORM_ROLE_ARN = $ROLE_ARN
OUT
  exit 0
fi

if [[ "$CONTEXT" == mk4 ]]; then
  echo "→ Environment mk4 (master only)"
  gh api -X PUT "repos/$REPO/environments/mk4" --input - >/dev/null <<'JSON'
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
  if ! gh api "repos/$REPO/environments/mk4/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx master; then
    gh api -X POST "repos/$REPO/environments/mk4/deployment-branch-policies" -f name=master -f type=branch >/dev/null
  fi
else
  # Made by contabo-k3s/README.md ("From GitHub"), with its other secrets: left as it is.
  gh api "repos/$REPO/environments/$ENVIRONMENT" >/dev/null \
    || { echo "GitHub environment $ENVIRONMENT does not exist: create it first (contabo-k3s/README.md, \"From GitHub\")." >&2; exit 1; }
  gh secret list --env "$ENVIRONMENT" --repo "$REPO" | grep -q '^SSH_PRIVATE_KEY' \
    || echo "Warning: environment $ENVIRONMENT has no SSH_PRIVATE_KEY; the workflow reaches this API through SSH with it."
fi

echo "→ Storing secret ${PREFIX}TERRAFORM_TOKEN (environment $ENVIRONMENT) and the API address and CA"
printf '%s' "$TOKEN" | gh secret set "${PREFIX}TERRAFORM_TOKEN" --env "$ENVIRONMENT" --repo "$REPO"
unset TOKEN
if [[ "$CONTEXT" == mk4 ]]; then
  gh variable set MK4_API_SERVER --repo "$REPO" --body "$API_SERVER"
  gh variable set MK4_CA_DATA --repo "$REPO" --body "$CA_DATA"
else
  printf '%s' "$API_SERVER" | gh secret set "${PREFIX}API_SERVER" --env "$ENVIRONMENT" --repo "$REPO"
  printf '%s' "$CA_DATA" | gh secret set "${PREFIX}CA_DATA" --env "$ENVIRONMENT" --repo "$REPO"
fi
gh variable set MK4_TERRAFORM_ROLE_ARN --repo "$REPO" --body "$ROLE_ARN"
echo "Done. The apply job runs once repository variable MINIKUBE_TERRAFORM_APPLY is true; start it for $CONTEXT with"
echo "  gh workflow run create-mk-infrastructure.yml --repo $REPO -f cluster=$CONTEXT -f plan_only=true"
