#!/usr/bin/env bash
# The OCI k3s workers (Always Free Arm instances, terraform/oci.auto.tfvars) as workers of the Contabo k3s cluster:
# terraform apply (network, instances, data volume) -> prepare the instances -> WireGuard link to the Contabo nodes ->
# k3s agent -> check -> Claude Remote Control. Runs the playbooks from ../contabo-k3s/ansible with both inventories.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TF="$ROOT/terraform"
CONTABO="$ROOT/../contabo-k3s"

usage() {
  cat <<'USAGE'
Usage: oci-k3s/apply.sh [--plan] [--yes]
       oci-k3s/apply.sh --ansible-only

  --plan           Show the Terraform plan and stop. Nothing is created.
  --yes            Apply without asking.
  --ansible-only   Skip Terraform: only configure the existing instances (again), e.g. after a Contabo node was added,
                   replaced or reinstalled (its WireGuard link is new).

Needs terraform, ansible-playbook (with Python netaddr) and jq, the SSH key of TF_VAR_ssh_public_key loaded in
ssh-agent, plus:
  OCI API key           ~/.oci/config (oci setup config), or TF_VAR_user_ocid, TF_VAR_fingerprint, TF_VAR_private_key
  TF_VAR_tenancy_ocid   the tenancy's OCID
  TF_VAR_ssh_public_key the public half of the SSH key (the same as for contabo-k3s)
  AWS credentials       the S3 state of both clusters
  K3S_TOKEN             the cluster join secret
Set region in terraform/oci.auto.tfvars first. Everything here stays inside Oracle's Always Free limits (the
variables refuse more), in the tenancy's home region only.
USAGE
}

plan_only=false
yes=false
ansible_only=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --plan) plan_only=true ;;
    --yes) yes=true ;;
    --ansible-only) ansible_only=true ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

for tool in terraform ansible-playbook jq; do
  command -v "$tool" >/dev/null || { echo "Missing $tool on PATH." >&2; exit 1; }
done
: "${TF_VAR_tenancy_ocid:?Set TF_VAR_tenancy_ocid (the tenancy OCID).}"
: "${TF_VAR_ssh_public_key:?Set TF_VAR_ssh_public_key (ssh-keygen -y -f <private key>).}"

terraform -chdir="$TF" init -input=false >/dev/null

if ! $ansible_only; then
  if $plan_only; then
    exec terraform -chdir="$TF" plan -input=false
  fi
  : "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  terraform -chdir="$TF" plan -input=false -out="$work/tfplan"
  if ! $yes; then
    read -r -p 'Apply this plan? Only "yes" applies it: ' answer
    [[ "$answer" == yes ]] || { echo "Nothing changed."; exit 1; }
  fi
  echo "==> terraform apply"
  terraform -chdir="$TF" apply -input=false "$work/tfplan"
fi
: "${K3S_TOKEN:?Set K3S_TOKEN (the cluster join secret).}"

# The Contabo inventory reads ../contabo-k3s/terraform's state.
terraform -chdir="$CONTABO/terraform" init -input=false >/dev/null
cd "$CONTABO/ansible"
ansible-galaxy collection install -r requirements.yml >/dev/null
play() { ansible-playbook -i terraform_provider.yml -i ../../oci-k3s/ansible/oci_terraform_provider.yml "$@"; }

if ! ansible -i ../../oci-k3s/ansible/oci_terraform_provider.yml oci --list-hosts 2>/dev/null | grep -q '^ *hosts ([1-9]'; then
  echo "No OCI instances in the state: run without --ansible-only first." >&2
  exit 1
fi

echo "==> Prepare the OCI instances (SSH, firewall, data volume)"
play ../../oci-k3s/ansible/prepare-oci.yml
echo "==> WireGuard link to the Contabo nodes"
play ../../oci-k3s/ansible/wireguard.yml
echo "==> k3s agent on the OCI nodes"
play k3s.orchestration.site --limit oci
echo "==> Check"
play ../../oci-k3s/ansible/verify-oci.yml
echo "==> Claude Remote Control"
play ../../oci-k3s/ansible/claude-remote-control.yml
echo "Done. Sign Claude in once on each OCI node (oci-k3s/README.md, Claude Remote Control)."
