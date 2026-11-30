#!/usr/bin/env bash
# Make the Contabo k3s cluster match contabo-k3s/terraform/nodes.auto.tfvars:
# drain removed workers (and uninstall k3s from them) -> terraform apply (orders / cancels VPS) -> firewall -> k3s on
# every node -> check.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TF="$ROOT/terraform"
ANSIBLE="$ROOT/ansible"

usage() {
  cat <<'USAGE'
Usage: contabo-k3s/reconcile.sh [--plan] [--yes]

  --plan   Show the Terraform plan and stop. Nothing is drained, ordered or cancelled.
  --yes    Apply without Terraform's confirmation prompt.

Edit contabo-k3s/terraform/nodes.auto.tfvars, then run this. Needs terraform, ansible-playbook (with Python
netaddr) and jq, plus:
  CNTB_OAUTH2_CLIENT_ID, CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER, CNTB_OAUTH2_PASS   Contabo API
  TF_VAR_ssh_public_key         the public half of the key loaded in ssh-agent (ssh-keygen -y -f <key>)
  AWS credentials               the S3 state
  K3S_TOKEN                     the cluster join secret
  ADMIN_CIDRS (optional)        who may reach the Kubernetes API
Applying orders paid servers, and cancels removed ones (billed until their contract ends).
USAGE
}

plan_only=false
approve=()
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    --plan) plan_only=true ;;
    --yes) approve=(-auto-approve) ;;
    *) echo "Unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

for tool in terraform ansible-playbook jq; do
  command -v "$tool" >/dev/null || { echo "Missing $tool on PATH." >&2; exit 1; }
done

terraform -chdir="$TF" init -input=false >/dev/null

if $plan_only; then
  exec terraform -chdir="$TF" plan -input=false
fi

: "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"
: "${TF_VAR_ssh_public_key:?Set TF_VAR_ssh_public_key (ssh-keygen -y -f <private key>).}"

# The names wanted after this run, from the variables rather than the state (the state still lists removed nodes).
desired="$(echo 'jsonencode(keys(var.nodes))' | terraform -chdir="$TF" console | jq -c 'fromjson')"
[[ "$desired" == \[* ]] || { echo "Could not read var.nodes: $desired" >&2; exit 1; }

cd "$ANSIBLE"
ansible-galaxy collection install -r requirements.yml >/dev/null

echo "==> Draining workers that are no longer in nodes.auto.tfvars"
ansible-playbook -i terraform_provider.yml drain-removed.yml -e "{\"desired_nodes\": $desired}"

echo "==> terraform apply"
terraform -chdir="$TF" apply -input=false ${approve[@]+"${approve[@]}"}

echo "==> Firewall"
ansible-playbook -i terraform_provider.yml prepare.yml

echo "==> k3s"
ansible-playbook -i terraform_provider.yml k3s.orchestration.site

echo "==> Check"
ansible-playbook -i terraform_provider.yml verify.yml -e "{\"desired_nodes\": $desired}"
