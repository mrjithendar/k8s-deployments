#!/usr/bin/env bash
# Pods that started before their namespace joined the mesh (create-contabo-k3s.yml, Infrastructure job). Istio injects
# its sidecar when a pod is created, so a namespace labelled istio-injection=enabled after its pods started leaves them
# without one until they restart. On 2026-11-30 namespace monitoring got the label (cluster-migration's "secrets" step
# copies mk4's labels) after Prometheus was running: its plain-text scrapes of the STRICT namespaces (redis, rag,
# moks-sre, jithendar) were reset, and ValkeyDown fired for a healthy Valkey.
#
#   mesh-sidecars.sh            list them, restart their Deployments, StatefulSets and DaemonSets, wait for each, then
#                               check that the new pods have a sidecar
#   mesh-sidecars.sh --check    list them only (the plan)
#
# Not counted: pods that opt out (sidecar.istio.io/inject "false", annotation or label), host-network pods (never
# injected), pods that finished or are going away, and Jobs' pods (the next run gets one). Pods of any other owner (an
# operator's, or none) are listed as a warning, not restarted. Runs with the cluster's kubeconfig (KUBECONFIG). A
# summary goes to $GITHUB_STEP_SUMMARY.
set -euo pipefail
mode=restart
case "${1:-}" in
  --check) mode=check ;;
  "") ;;
  *)
    echo "usage: $0 [--check]" >&2
    exit 2
    ;;
esac
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
K=(kubectl --request-timeout=30s)

# "<namespace> <owner kind> <owner name> <pod>" for every pod in a mesh namespace that lacks its sidecar.
missing() {
  local ns
  for ns in $("${K[@]}" get namespaces -l istio-injection=enabled -o jsonpath='{.items[*].metadata.name}'); do
    "${K[@]}" -n "$ns" get pods -o json | jq -r --arg ns "$ns" '
      .items[]
      | select(.metadata.deletionTimestamp == null)
      | select(.status.phase == "Running" or .status.phase == "Pending")
      | select((.metadata.annotations["sidecar.istio.io/inject"] // "") != "false")
      | select((.metadata.labels["sidecar.istio.io/inject"] // "") != "false")
      | select(.spec.hostNetwork != true)
      | select([.spec.containers[]?.name, .spec.initContainers[]?.name] | any(. == "istio-proxy") | not)
      | ((.metadata.ownerReferences // []) | map(select(.controller == true)) | first // {}) as $o
      | "\($ns) \($o.kind // "-") \($o.name // "-") \(.metadata.name)"'
  done
}

# A ReplicaSet's pods belong to its Deployment.
owner() {
  local ns="$1" kind="$2" name="$3"
  if [[ "$kind" == ReplicaSet ]]; then
    local up
    up="$("${K[@]}" -n "$ns" get replicaset "$name" \
      -o jsonpath='{range .metadata.ownerReferences[?(@.controller==true)]}{.kind} {.name}{end}')"
    [[ -n "$up" ]] && {
      echo "$up"
      return
    }
  fi
  echo "$kind $name"
}

restart=()
others=()
while read -r ns kind name pod; do
  [[ -n "$ns" ]] || continue
  read -r kind name < <(owner "$ns" "$kind" "$name")
  case "$kind" in
    Job) continue ;;
    Deployment | StatefulSet | DaemonSet)
      echo "no sidecar: $ns/$pod ($kind $name)"
      restart+=("$ns $(tr '[:upper:]' '[:lower:]' <<<"$kind")/$name")
      ;;
    *)
      echo "::warning::no sidecar: $ns/$pod (owner $kind $name, not restarted here: restart it by hand)"
      others+=("$ns/$pod")
      ;;
  esac
done < <(missing)

mapfile -t restart < <(printf '%s\n' "${restart[@]}" | sed '/^$/d' | sort -u)

{
  echo '### Mesh sidecars'
  if [[ ${#restart[@]} -eq 0 && ${#others[@]} -eq 0 ]]; then
    echo 'Every pod in a mesh namespace has its Istio sidecar.'
  else
    [[ ${#restart[@]} -eq 0 ]] || echo "Started before their namespace joined the mesh ($mode): ${restart[*]}"
    [[ ${#others[@]} -eq 0 ]] || echo "Without a sidecar, other owners (by hand): ${others[*]}"
  fi
} >>"$summary"

if [[ "$mode" == check || ${#restart[@]} -eq 0 ]]; then
  [[ ${#restart[@]} -eq 0 ]] || echo "::warning::${#restart[@]} workload(s) started without their Istio sidecar; an apply restarts them: ${restart[*]}"
  exit 0
fi

for item in "${restart[@]}"; do
  read -r ns workload <<<"$item"
  echo "restart $ns $workload"
  "${K[@]}" -n "$ns" rollout restart "$workload"
done
# Plain kubectl: --request-timeout would cut the watch short; --timeout bounds it.
for item in "${restart[@]}"; do
  read -r ns workload <<<"$item"
  kubectl -n "$ns" rollout status "$workload" --timeout=10m
done

# The new pods must have one: if not, Istio's injector did not run (webhook, revision label).
left=()
while read -r ns kind name pod; do
  [[ -n "$ns" ]] || continue
  read -r kind name < <(owner "$ns" "$kind" "$name")
  item="$ns $(tr '[:upper:]' '[:lower:]' <<<"$kind")/$name"
  printf '%s\n' "${restart[@]}" | grep -qxF "$item" && left+=("$ns/$pod")
done < <(missing)
if [[ ${#left[@]} -gt 0 ]]; then
  echo "::error::Restarted, still without an Istio sidecar (is istiod's injection webhook answering?): ${left[*]}"
  exit 1
fi
echo "${#restart[@]} workload(s) restarted with their sidecar"
