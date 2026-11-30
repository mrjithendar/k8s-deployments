#!/usr/bin/env bash
# Make the Contabo k3s cluster match contabo-k3s/terraform/nodes.auto.tfvars:
# drain removed workers (and uninstall k3s from them) -> terraform apply (orders / cancels VPS, private network, points
# the hostname at the load balancer) -> private network cards -> firewall -> k3s control plane -> reset agents of a
# previous control plane -> k3s on every node -> HAProxy -> check.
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
  CLOUDFLARE_API_TOKEN          only when cloudflare is set in nodes.auto.tfvars
  REPLACE_NODES (optional)      node names to rebuild, comma separated: cancelled and ordered again with
                                today's settings (how a server changes region or plan)
Applying orders paid servers, and cancels removed ones (billed until their contract ends).
USAGE
}

# -replace=... for every name in REPLACE_NODES. Servers taken over by instance_id cannot be rebuilt this way.
replace=()
IFS=', ' read -r -a replace_names <<<"${REPLACE_NODES:-}"
for name in ${replace_names[@]+"${replace_names[@]}"}; do
  [[ "$name" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || { echo "Not a node name in REPLACE_NODES: $name" >&2; exit 2; }
  replace+=("-replace=contabo_instance.node[\"$name\"]")
done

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

# Servers bought in the control panel may be named by their vmiNNNNNNN name; Terraform needs their instance ids.
# This rewrites the names in nodes.auto.tfvars (in CI, the runner's copy of the file).
"$ROOT/instance-ids.sh" --resolve "$TF/nodes.auto.tfvars"

terraform -chdir="$TF" init -input=false >/dev/null

if $plan_only; then
  exec terraform -chdir="$TF" plan -input=false ${replace[@]+"${replace[@]}"}
fi

: "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"
: "${TF_VAR_ssh_public_key:?Set TF_VAR_ssh_public_key (ssh-keygen -y -f <private key>).}"

# The k3s nodes wanted after this run, from the variables rather than the state (the state still lists removed
# nodes). The HAProxy server (role lb) is not in the cluster.
desired="$(echo 'jsonencode([for name, node in var.nodes : name if node.role != "lb"])' \
  | terraform -chdir="$TF" console | jq -c 'fromjson')"
[[ "$desired" == \[* ]] || { echo "Could not read var.nodes: $desired" >&2; exit 1; }

# The servers' public addresses as Contabo reports them now. The inventory in the state keeps the ones of the last
# apply until this run's apply, and a server moved to another data center (or reinstalled there) has a new one: the
# drain would wait on the old address until SSH times out. A refresh-only plan reads them and changes nothing.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
terraform -chdir="$TF" plan -refresh-only -input=false -lock-timeout=5m -out="$work/refresh" >/dev/null
addresses="$(terraform -chdir="$TF" show -json "$work/refresh" | jq -c '[.prior_state.values.root_module.resources[]?
  | select(.mode == "managed" and .type == "contabo_instance")
  | {key: .index, value: (.values.ip_config[0].v4[0].ip // empty)}] | from_entries')"
rm -f "$work/refresh"

cd "$ANSIBLE"
ansible-galaxy collection install -r requirements.yml >/dev/null

echo "==> Draining workers that are no longer in nodes.auto.tfvars"
ansible-playbook -i terraform_provider.yml drain-removed.yml \
  -e "{\"desired_nodes\": $desired, \"current_addresses\": $addresses}"

echo "==> terraform apply"
terraform -chdir="$TF" apply -input=false ${replace[@]+"${replace[@]}"} ${approve[@]+"${approve[@]}"}

echo "==> Private network cards (if the nodes are in a private network)"
ansible-playbook -i terraform_provider.yml private-network.yml

echo "==> Firewall"
ansible-playbook -i terraform_provider.yml prepare.yml

# The server first: a replaced master is a new cluster, and agents of the old one are reset before they are pointed
# at it (their service would wait for ever).
echo "==> k3s control plane"
ansible-playbook -i terraform_provider.yml k3s.orchestration.site --limit server

echo "==> Agents of a previous control plane"
ansible-playbook -i terraform_provider.yml k3s-rejoin.yml

echo "==> k3s"
ansible-playbook -i terraform_provider.yml k3s.orchestration.site

echo "==> HAProxy (if there is a node with role lb)"
ansible-playbook -i terraform_provider.yml load-balancer.yml

echo "==> Check"
ansible-playbook -i terraform_provider.yml verify.yml -e "{\"desired_nodes\": $desired}"
