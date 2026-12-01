#!/usr/bin/env bash
# Make the Contabo k3s cluster match the servers in the Contabo account (terraform/nodes.tf reads them; the plans in
# terraform/nodes.auto.tfvars decide which are nodes): terraform plan -> drain removed workers (and uninstall k3s from
# them) -> apply that plan (takes new servers over, cancels removed ones, private network, points the hostname at the
# load balancer) -> private network cards -> firewall -> k3s control plane -> reset agents of a previous control
# plane -> HAProxy -> k3s on the workers -> check. The workflow runs the part up to HAProxy in one job
# (--control-plane-only), then one job per worker (--workers) and a last one for the check (--check).
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TF="$ROOT/terraform"
ANSIBLE="$ROOT/ansible"

usage() {
  cat <<'USAGE'
Usage: contabo-k3s/reconcile.sh [--plan] [--yes] [--plan-file <file>] [--control-plane-only]
       contabo-k3s/reconcile.sh --workers <name>[,<name>...]
       contabo-k3s/reconcile.sh --check <node>[,<node>...]
       contabo-k3s/reconcile.sh --edge

  --plan                 Show the Terraform plan and stop. Nothing is drained, taken over or cancelled.
  --yes                  Apply without asking.
  --plan-file <file>     Apply this saved plan (terraform plan -out) instead of making one: the workflow applies the
                         plan its checks looked at.
  --control-plane-only   Stop after the control plane and HAProxy: leave the workers and the check to the two below.
  --workers <names>      Only install k3s on these workers (the control plane must be up). Needs K3S_TOKEN.
  --check <nodes>        Only check that these are exactly the nodes in the inventory, and all Ready.
  --edge                 Only (re)configure HAProxy on the workers in front of the Istio gateway (ansible/edge.yml),
                         once ../minikube-infrastructure has installed the gateway.

Buy or rename servers in the Contabo control panel (terraform/nodes.auto.tfvars says how), then run this. Needs
terraform, ansible-playbook (with Python netaddr), curl, jq and uuidgen, plus:
  CNTB_OAUTH2_CLIENT_ID, CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER, CNTB_OAUTH2_PASS   Contabo API
  TF_VAR_ssh_public_key         the public half of the key loaded in ssh-agent (ssh-keygen -y -f <key>)
  AWS credentials               the S3 state
  K3S_TOKEN                     the cluster join secret
  ADMIN_CIDRS (optional)        who may reach the Kubernetes API
  CLOUDFLARE_API_TOKEN          only when cloudflare is set in nodes.auto.tfvars
Applying REINSTALLS servers new to the cluster, and cancels servers that left it (billed until their contract ends).
USAGE
}

plan_only=false
yes=false
plan_file=""
mode=all # all | control-plane | workers | check | edge
names=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --plan) plan_only=true ;;
    --yes) yes=true ;;
    --plan-file) plan_file="${2:?--plan-file needs a file}"; shift ;;
    --control-plane-only) mode=control-plane ;;
    --workers) mode=workers; names="${2:?--workers needs node names}"; shift ;;
    --check) mode=check; names="${2:?--check needs node names}"; shift ;;
    --edge) mode=edge ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

tools=(terraform ansible-playbook jq)
[[ "$mode" == workers || "$mode" == check || "$mode" == edge ]] || tools+=(curl uuidgen)
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null || { echo "Missing $tool on PATH." >&2; exit 1; }
done

# --workers and --check: node names, comma separated.
if [[ -n "$names" ]]; then
  IFS=',' read -r -a list <<<"$names"
  [[ ${#list[@]} -gt 0 ]] || { echo "No node names given." >&2; exit 2; }
  for name in "${list[@]}"; do
    [[ "$name" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || { echo "Not a node name: $name" >&2; exit 2; }
  done
fi
[[ "$mode" != workers ]] || : "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"

terraform -chdir="$TF" init -input=false >/dev/null

if [[ "$mode" == workers || "$mode" == check || "$mode" == edge ]]; then
  cd "$ANSIBLE"
  ansible-galaxy collection install -r requirements.yml >/dev/null
  if [[ "$mode" == edge ]]; then
    echo "==> Edge: HAProxy on the workers in front of the Istio gateway"
    exec ansible-playbook -i terraform_provider.yml edge.yml
  fi
  if [[ "$mode" == workers ]]; then
    echo "==> k3s on $names"
    # Only workers: a name that is not one matches no host, and Ansible stops there.
    ansible-playbook -i terraform_provider.yml flannel-backend.yml --limit "${names//,/:}:&agent"
    exec ansible-playbook -i terraform_provider.yml k3s.orchestration.site --limit "${names//,/:}:&agent"
  fi
  echo "==> Check"
  exec ansible-playbook -i terraform_provider.yml verify.yml \
    -e "{\"desired_nodes\": $(printf '%s\n' "${list[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')}"
fi

if $plan_only; then
  exec terraform -chdir="$TF" plan -input=false
fi

: "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"
: "${TF_VAR_ssh_public_key:?Set TF_VAR_ssh_public_key (ssh-keygen -y -f <private key>).}"

if [[ -z "$plan_file" ]]; then
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  plan_file="$work/tfplan"
  terraform -chdir="$TF" plan -input=false -out="$plan_file"
  if ! $yes; then
    read -r -p 'Apply this plan? Only "yes" applies it: ' answer
    [[ "$answer" == yes ]] || { echo "Nothing changed."; exit 1; }
  fi
fi
plan_file="$(cd -- "$(dirname -- "$plan_file")" && pwd)/$(basename -- "$plan_file")"

# From the plan: the k3s nodes after this run (the state still lists removed ones, and the servers are only read when
# planning), and the servers' public addresses as Contabo reports them now. The inventory keeps the last apply's
# addresses until this run's apply, and a server moved to another data center (or reinstalled there) has a new one:
# the drain would wait on the old address until SSH times out.
plan_json="$(terraform -chdir="$TF" show -json "$plan_file")"
desired="$(jq -c '.planned_values.outputs.k3s_nodes.value' <<<"$plan_json")"
[[ "$desired" == \[\"* ]] || { echo "The plan has no k3s_nodes output: $desired" >&2; exit 1; }
addresses="$(jq -c '[.prior_state.values.root_module.resources[]?
  | select(.mode == "managed" and .type == "contabo_instance")
  | {key: .index, value: (.values.ip_config[0].v4[0].ip // empty)}] | from_entries' <<<"$plan_json")"
unset plan_json

cd "$ANSIBLE"
ansible-galaxy collection install -r requirements.yml >/dev/null

echo "==> Draining workers that left the cluster"
ansible-playbook -i terraform_provider.yml drain-removed.yml \
  -e "{\"desired_nodes\": $desired, \"current_addresses\": $addresses}"

echo "==> terraform apply"
terraform -chdir="$TF" apply -input=false "$plan_file"

echo "==> Private network cards (if the nodes are in a private network)"
ansible-playbook -i terraform_provider.yml private-network.yml

echo "==> Firewall"
ansible-playbook -i terraform_provider.yml prepare.yml

# The server first: a replaced master is a new cluster, and agents of the old one are reset before they are pointed
# at it (their service would wait for ever). k3s-ansible restarts the server every time: admission-guard.yml stops
# before that when an admission policy would keep it from starting again, and server-ready.yml checks that it stays up.
echo "==> k3s control plane"
ansible-playbook -i terraform_provider.yml admission-guard.yml
ansible-playbook -i terraform_provider.yml flannel-backend.yml --limit server
ansible-playbook -i terraform_provider.yml k3s.orchestration.site --limit server
ansible-playbook -i terraform_provider.yml server-ready.yml

echo "==> Agents of a previous control plane"
ansible-playbook -i terraform_provider.yml k3s-rejoin.yml

echo "==> HAProxy (if there is a node with role lb)"
ansible-playbook -i terraform_provider.yml load-balancer.yml

if [[ "$mode" == control-plane ]]; then
  echo "Control plane done: the workers and the check run next."
  exit 0
fi

# The control plane is done (above): the workers only. Ansible refuses a --limit that matches no host.
echo "==> k3s workers"
if ansible -i terraform_provider.yml agent --list-hosts 2>/dev/null | grep -q '^ *hosts ([1-9]'; then
  ansible-playbook -i terraform_provider.yml flannel-backend.yml --limit agent
  ansible-playbook -i terraform_provider.yml k3s.orchestration.site --limit agent
else
  echo "No workers."
fi

echo "==> Check"
ansible-playbook -i terraform_provider.yml verify.yml -e "{\"desired_nodes\": $desired}"
