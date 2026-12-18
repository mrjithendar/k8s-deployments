#!/usr/bin/env bash
# Look-only security audit of the Contabo cluster's servers, after Contabo's notice of 2026-12-17 (master-1 and
# workers 1 to 3 may have been reachable in its November incident). Changes nothing on any server or in the cluster.
#
#   ./security-audit.sh NODES_JSON NODE[,NODE...]     NODES_JSON: `terraform output -json nodes` of contabo-k3s/terraform
#
# For each node, over SSH as root (SSH_KEY, default ~/.ssh/k3s): security-audit-node.sh, which looks at accounts, SSH
# keys and logins, scheduled tasks and services, system files against their packages, the k3s binary, running
# processes and listening ports. The k3s binary's checksum is compared here with the one k3s publishes for its version.
# With KUBECONFIG set (an admin kubeconfig), also the cluster: who is cluster-admin, long-lived ServiceAccount tokens,
# privileged and host pods, DaemonSets, static pods and admission webhooks.
#
# Output: one line per finding, "<node> <section> <OK|LOOK|INFO> <text>", then a count of LOOK lines per node. LOOK is
# for a person to check, not proof of a break-in. The workflow (security-audit.yml) runs it with public logs, so
# nothing printed holds an address, a password hash, file contents or a secret value. Exit 0 even with LOOK lines;
# 1 when a node could not be checked.
set -Eeuo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
(($# == 2)) || { sed -n '2,/^set /p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
nodes_json="$(cat "$1")"
IFS=, read -r -a wanted <<<"$2"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/k3s}"
for bin in ssh ssh-keygen jq curl awk; do command -v "$bin" >/dev/null || { echo "Missing: $bin" >&2; exit 1; }; done

# The keys that belong: SSH_PRIVATE_KEY's public half.
known=("$(ssh-keygen -lf <(ssh-keygen -y -P '' -f "$SSH_KEY") | awk '{print $2}')")

declare -A k3s_sums=()
k3s_expected() {   # k3s_expected VERSION -> the published sha256 of the amd64 binary
  local v=$1
  if [[ -z ${k3s_sums[$v]+x} ]]; then
    k3s_sums[$v]="$(curl -fsSL --retry 3 "https://github.com/k3s-io/k3s/releases/download/${v//+/%2B}/sha256sum-amd64.txt" 2>/dev/null \
      | awk '$2 == "k3s" {print $1}')" || k3s_sums[$v]=''
  fi
  printf '%s' "${k3s_sums[$v]}"
}

failed=0
declare -A looks=()
for node in "${wanted[@]}"; do
  ip="$(jq -r --arg n "$node" '.[$n].ipv4 // empty' <<<"$nodes_json")"
  if [[ -z $ip ]]; then echo "$node - LOOK not in the cluster's Terraform state, not checked"; failed=1; continue; fi
  if ! raw="$(ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 \
      -o StrictHostKeyChecking=accept-new "root@$ip" "bash -s -- $(printf '%q ' "${known[@]}")" \
      <"$here/security-audit-node.sh" 2>/dev/null)"; then
    echo "$node - LOOK could not run the audit over SSH"; failed=1; continue
  fi
  n=0
  while IFS=$'\t' read -r section level text; do
    if [[ $section == k3s && $text =~ ^version\ ([^ ]+)\ sha256\ ([0-9a-f]{64})$ ]]; then
      version="${BASH_REMATCH[1]}" sum="${BASH_REMATCH[2]}"
      expected="$(k3s_expected "$version")"
      if [[ -z $expected ]]; then level=INFO text="binary $version: could not fetch k3s's published checksum"
      elif [[ $sum == "$expected" ]]; then level=OK text="binary $version matches k3s's published checksum"
      else level=LOOK text="binary $version does not match k3s's published checksum"
      fi
    fi
    [[ $level == LOOK ]] && n=$((n + 1))
    printf '%s %s %s %s\n' "$node" "$section" "$level" "$text"
  done <<<"$raw"
  looks[$node]=$n
done

# --- the cluster, with an admin kubeconfig ----------------------------------------------------------------------------
if [[ -n ${KUBECONFIG:-} ]] && command -v kubectl >/dev/null; then
  k() { kubectl --request-timeout=60s "$@"; }
  c() { printf 'cluster %s %s %s\n' "$1" "$2" "$3"; }
  n=0
  admins="$(k get clusterrolebindings,rolebindings -A -o json | jq -r '.items[]
    | select(.roleRef.name == "cluster-admin")
    | .metadata.name as $b | (.subjects // [])[] | "\($b) -> \(.kind) \(if .namespace then .namespace + "/" else "" end)\(.name)"')"
  c rbac INFO "bound to cluster-admin: $(paste -sd';' - <<<"$admins" | sed 's/;/; /g')"
  recent="$(k get clusterrolebindings,rolebindings -A -o json | jq -r --arg since "$(date -u -d '-3 days' +%FT%TZ)" '.items[]
    | select(.metadata.creationTimestamp > $since) | "\(.kind) \(.metadata.namespace // "")/\(.metadata.name)"')"
  [[ -z $recent ]] || c rbac INFO "role bindings made in the last 3 days: $(paste -sd, - <<<"$recent")"
  tokens="$(k get secrets -A --field-selector type=kubernetes.io/service-account-token \
    -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"
  c tokens INFO "long-lived ServiceAccount tokens: ${tokens:+$(paste -sd, - <<<"$tokens")}${tokens:-none}"
  hostpods="$(k get pods -A -o json | jq -r '.items[]
    | select(.spec.hostPID or .spec.hostNetwork or .spec.hostIPC
             or ([.spec.containers[], (.spec.initContainers // [])[]] | any(.securityContext.privileged == true)))
    | "\(.metadata.namespace)/\((.metadata.ownerReferences // [{}])[0].name // .metadata.name)"' | sort -u)"
  c pods INFO "privileged or host pods (by owner): $(paste -sd, - <<<"$hostpods")"
  ds="$(k get daemonsets -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"
  c pods INFO "DaemonSets: $(paste -sd, - <<<"$ds")"
  static="$(k get pods -A -o json | jq -r '.items[] | select(.metadata.annotations["kubernetes.io/config.mirror"])
    | "\(.metadata.namespace)/\(.metadata.name)"')"
  if [[ -n $static ]]; then c pods LOOK "static pods (from a file on a node): $(paste -sd, - <<<"$static")"; n=$((n + 1))
  else c pods OK "no static pods"; fi
  hooks="$(k get mutatingwebhookconfigurations,validatingwebhookconfigurations -o jsonpath='{range .items[*]}{.kind}/{.metadata.name}{"\n"}{end}')"
  c webhooks INFO "admission webhooks: $(paste -sd, - <<<"$hooks" | sed 's/WebhookConfiguration//g')"
  nodes="$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name} (since {.metadata.creationTimestamp}){"\n"}{end}')"
  c nodes INFO "$(paste -sd, - <<<"$nodes")"
  looks[cluster]=$n
fi

echo
echo "== LOOK lines per node"
for node in "${!looks[@]}"; do echo "$node: ${looks[$node]}"; done | sort
exit "$failed"
