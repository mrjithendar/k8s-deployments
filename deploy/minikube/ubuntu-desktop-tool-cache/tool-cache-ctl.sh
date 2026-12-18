#!/usr/bin/env bash
# The desktop's tool cache (KAN-255: deploy/minikube/ubuntu-desktop-tool-cache, docs/contabo-worker-4-desktop.md, Tool
# cache), run by "Ubuntu Desktop - Tool cache" (.github/workflows/ubuntu-desktop-tool-cache.yml).
#
#   tool-cache-ctl.sh status       the new cache (pod, node, Ready, volume, /healthz, what it holds, R2 in the log) and
#                                  what is left of the old one in namespace jithendar
#   tool-cache-ctl.sh copy-data    copies the old cache's files (jithendar/lab-tool-cache, a local folder on worker-3)
#                                  into the new volume on the GUI node: stops the new cache, reads the files out of
#                                  the old pod with `kubectl exec` (nothing on that node is changed), writes them through
#                                  a short-lived pod on the GUI node, compares count and bytes, starts the cache again.
#                                  The old cache stays as it is.
#   tool-cache-ctl.sh restart      a new cache pod (after the R2 Secret changed)
#   tool-cache-ctl.sh verify       Ready on the GUI node (never worker-3), /healthz, the R2 copy in the log, then from the
#                                  desktop: pip, npm, apt-get and terraform init through the cache, and the cache's log
#                                  shows those hits
#   tool-cache-ctl.sh remove-old   deletes the old cache in jithendar: Deployment, Service, PVC and Secret
#                                  lab-tool-cache(-r2, -metrics), its NetworkPolicy. Only with CONFIRM=yes, and only after verify passes. The old
#                                  volume's folder stays on worker-3 (local-path keeps it; nothing runs on that node).
#
# Writes a summary to $GITHUB_STEP_SUMMARY when it is set. Needs KUBECONFIG.
set -euo pipefail
ns="${CACHE_NAMESPACE:-ubuntu-desktop}"
name="${CACHE_NAME:-tool-cache}"
old_ns=jithendar
old_name=lab-tool-cache
desktop_pod="${DESKTOP_POD:-ubuntu-desktop-0}"
dir=/var/cache/lab-tools
url="http://$name.$ns.svc.cluster.local:8080"
timeout="${CACHE_TIMEOUT:-600s}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
k() { kubectl --request-timeout=30s -n "$ns" "$@"; }
ko() { kubectl --request-timeout=30s -n "$old_ns" "$@"; }

note() { echo "$*"; echo "- $*" >> "$summary"; }
fail() { echo "::error::$*"; echo "- **Failed:** $*" >> "$summary"; exit 1; }

installed() { k get deployment "$name" >/dev/null 2>&1; }
cache_pod() { k get pod -l "app.kubernetes.io/name=$name" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true; }
old_pod() { ko get pod -l "app=$old_name" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true; }
# Python inside the cache's container (the Lab image: python3, no curl).
in_cache() { kubectl -n "$ns" exec -i "$1" -c cache -- python3 -c "$2"; }

# Count and bytes of the cache's files, leaving out downloads in progress (.part-*): "<files> <bytes>".
COUNT_PY='
import os, sys
n = b = 0
for root, dirs, files in os.walk(sys.argv[1]):
    for f in files:
        if f.startswith(".part-"):
            continue
        p = os.path.join(root, f)
        if os.path.isfile(p) and not os.path.islink(p):
            n += 1; b += os.path.getsize(p)
print(n, b)'

wait_ready() {
  k rollout status "deployment/$name" --timeout="$timeout" || fail "$name did not become Ready within $timeout"
}

# ---- status -------------------------------------------------------------------------------------------------------
status() {
  echo "### Desktop tool cache" >> "$summary"
  if ! installed; then
    note "New cache: not installed (apply minikube-infrastructure, scope infrastructure only)"
  else
    note "Replicas wanted: $(k get deployment "$name" -o jsonpath='{.spec.replicas}') (0 = stopped)"
    local claim pv policy
    claim="$(k get pvc "$name" -o jsonpath='{.status.phase}, {.status.capacity.storage}' 2>/dev/null || true)"
    pv="$(k get pvc "$name" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
    [[ -z "$pv" ]] || policy="$(kubectl --request-timeout=30s get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}, node {.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}' 2>/dev/null || true)"
    note "Volume: ${claim:-none yet (made when the pod is first scheduled)}${policy:+, reclaim policy $policy}"
    k get secret "$name-r2" >/dev/null 2>&1 && note "R2 Secret $name-r2: present" || note "R2 Secret $name-r2: missing (run r2-secret)"
    local pod
    pod="$(cache_pod)"
    if [[ -z "$pod" ]]; then
      note "Pod: none running"
    else
      note "Pod: $pod, node $(k get pod "$pod" -o jsonpath='{.spec.nodeName}'), Ready=$(k get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'), containers $(k get pod "$pod" -o jsonpath='{range .status.containerStatuses[*]}{.name} {end}')"
      note "Health: $(in_cache "$pod" 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8080/healthz", timeout=5).read().decode().strip())' 2>&1 | tail -n 1)"
      note "Holds: $(in_cache "$pod" '
import json, urllib.request
m = json.load(urllib.request.urlopen("http://127.0.0.1:8080/manifest", timeout=30))
f = m["files"]
print(f"{sum(x[\"on_volume\"] for x in f)} of {len(f)} tool files on the volume, {sum(x[\"in_r2\"] for x in f)} known in R2; mirrors {\",\".join(m[\"mirrors\"])}; {len(m[\"skipped\"])} skipped")' 2>&1 | tail -n 1)"
      note "Files on the volume: $(in_cache "$pod" "$COUNT_PY" "$dir" 2>/dev/null | awk '{printf "%d files, %.1f GiB", $1, $2/1073741824}')"
      note "R2 in the log: $(r2_log "$pod")"
    fi
  fi
  echo "### Old cache (jithendar)" >> "$summary"
  if ko get deployment "$old_name" >/dev/null 2>&1; then
    local op
    op="$(old_pod)"
    note "Old cache: Deployment present${op:+, pod $op on $(ko get pod "$op" -o jsonpath='{.spec.nodeName}')}; PVC $(ko get pvc "$old_name" -o jsonpath='{.status.phase} {.status.capacity.storage}' 2>/dev/null || echo none)"
  else
    note "Old cache: Deployment gone; PVC $(ko get pvc "$old_name" -o jsonpath='{.status.phase}' 2>/dev/null || echo gone), Secret $(ko get secret "$old_name-r2" -o name 2>/dev/null || echo gone)"
  fi
}

# "<copied> copied, <failed> failed, manifest written <n>" since the pod started.
r2_log() {
  k logs "$1" -c cache 2>/dev/null | awk '
    /"event": "tool_cache_r2_copied"/ {c++}
    /"event": "tool_cache_r2_failed"/ {f++}
    /"event": "tool_cache_manifest_written"/ {m++}
    /"event": "tool_cache_ready"/ && /"r2_copy": true/ {on = 1}
    END {printf "R2 copy %s, %d copied, %d failed, manifest written %d times", (on ? "on" : "off"), c, f, m}'
}

# ---- copy-data ----------------------------------------------------------------------------------------------------
copy_data() {
  echo "### Copy the old cache's files" >> "$summary"
  installed || fail "the new cache is not installed yet: apply minikube-infrastructure (infrastructure only) first"
  local op src helper=tool-cache-copy before after node
  op="$(old_pod)"
  [[ -n "$op" ]] || fail "no running pod of $old_ns/$old_name to read from"
  [[ "$(ko get pod "$op" -o jsonpath='{.status.containerStatuses[?(@.name=="cache")].ready}')" == true ]] \
    || echo "::notice::The old cache container is not Ready; its files are read all the same."
  src="$(ko exec "$op" -c cache -- python3 -c "$COUNT_PY" "$dir")" || fail "could not read the old cache's files"
  note "Old cache: $(awk '{printf "%d files, %.1f GiB", $1, $2/1073741824}' <<<"$src") (read only; nothing on its node changes)"

  node="$(k get deployment "$name" -o jsonpath='{.spec.template.spec.nodeSelector.kubernetes\.io/hostname}')"
  [[ -n "$node" && "$node" != worker-3 ]] || fail "the new cache is not pinned to the GUI node (node: ${node:-none})"
  # The cache must not write while the files arrive (it deletes a file whose sha256 does not match yet).
  k scale "deployment/$name" --replicas=0 >/dev/null
  k wait --for=delete pod -l "app.kubernetes.io/name=$name" --timeout=180s >/dev/null 2>&1 || true
  trap 'k delete pod "$helper" --ignore-not-found --wait=false >/dev/null 2>&1 || true; k scale "deployment/'"$name"'" --replicas=1 >/dev/null 2>&1 || true' EXIT
  local image
  image="$(k get deployment "$name" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  k delete pod "$helper" --ignore-not-found >/dev/null
  # The same image, user and node as the cache; it only waits while the files are written into the volume.
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $helper
  labels: {app.kubernetes.io/name: $helper, app.kubernetes.io/part-of: ubuntu-desktop}
  annotations: {sidecar.istio.io/inject: "false"}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  nodeSelector: {moks.io/gui: "true", kubernetes.io/hostname: "$node"}
  securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, fsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: cache
      image: $image
      command: [python3, -c, "import time; time.sleep(7200)"]
      resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {cpu: "1", memory: 512Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: cache, mountPath: $dir}]
  volumes: [{name: cache, persistentVolumeClaim: {claimName: $name}}]
YAML
  k wait --for=condition=Ready "pod/$helper" --timeout=300s >/dev/null || fail "the copy pod did not start"
  [[ "$(k get pod "$helper" -o jsonpath='{.spec.nodeName}')" == "$node" ]] || fail "the copy pod is not on $node"

  # A tar stream from the old pod to the copy pod (Python's tarfile: both run the Lab image). Downloads in progress
  # are left out; a file already on the new volume is replaced.
  local started=$SECONDS
  set +e
  kubectl -n "$old_ns" exec "$op" -c cache -- python3 -c '
import os, sys, tarfile
with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as t:
    t.add(sys.argv[1], arcname=".", filter=lambda i: None if os.path.basename(i.name).startswith(".part-") else i)' "$dir" \
    | kubectl -n "$ns" exec -i "$helper" -c cache -- python3 -c '
import sys, tarfile
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as t:
    t.extractall(sys.argv[1], filter="data")' "$dir"
  local rc=("${PIPESTATUS[@]}")
  set -e
  [[ "${rc[0]}" == 0 && "${rc[1]}" == 0 ]] || fail "the copy stopped (read ${rc[0]}, write ${rc[1]}); run copy-data again"
  after="$(k exec "$helper" -c cache -- python3 -c "$COUNT_PY" "$dir")"
  note "New volume: $(awk '{printf "%d files, %.1f GiB", $1, $2/1073741824}' <<<"$after"), copied in $(( SECONDS - started ))s"
  read -r sn sb <<<"$src"; read -r an ab <<<"$after"
  (( an >= sn && ab >= sb )) || fail "the new volume has fewer files or bytes than the old one ($an/$sn files, $ab/$sb bytes)"
  k delete pod "$helper" --wait=true >/dev/null
  trap - EXIT
  k scale "deployment/$name" --replicas=1 >/dev/null
  wait_ready
  note "Copied: every file of the old cache is on the new volume; the cache is running again (it checks each file's sha256 before serving it)"
}

# ---- verify -------------------------------------------------------------------------------------------------------
# Runs in the desktop's container, as root (pip, npm, apt) or as the desktop user (terraform), in a scratch folder.
in_desktop() { kubectl -n "$ns" exec -i "$desktop_pod" -c desktop -- "$@"; }

verify() {
  echo "### Verify the desktop tool cache" >> "$summary"
  installed || fail "the new cache is not installed"
  wait_ready
  local pod node since
  pod="$(cache_pod)"
  node="$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  [[ "$node" != worker-3 ]] || fail "the cache pod runs on worker-3"
  [[ "$node" == "$(k get deployment "$name" -o jsonpath='{.spec.template.spec.nodeSelector.kubernetes\.io/hostname}')" ]] \
    || fail "the cache pod is not on its pinned node"
  note "Cache: $pod Ready on $node"
  [[ "$(in_cache "$pod" 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8080/healthz", timeout=5).status)')" == 200 ]] \
    || fail "/healthz does not answer 200"
  note "Health: /healthz answers 200"
  local r2
  r2="$(r2_log "$pod")"
  note "R2: $r2"
  [[ "$r2" == "R2 copy on"* ]] || fail "the R2 copy is off: run r2-secret"
  [[ "$r2" != *" 0 failed"* ]] && fail "R2 uploads fail (tool_cache_r2_failed in the log)"
  [[ "$r2" == *"manifest written 0 times" ]] && echo "::warning::The start-up prefetch has not written the manifest to R2 yet; run verify again when it has."

  # From the desktop. Each line is one install through the cache; the cache's log must then show it.
  k get pod "$desktop_pod" >/dev/null 2>&1 || fail "the desktop pod $desktop_pod is not running"
  since="$(date -u +%FT%TZ)"
  local failed=()
  in_desktop test -s /etc/pip.conf -a -s /usr/local/etc/npmrc >/dev/null 2>&1 \
    || echo "::warning::The desktop has no cache settings yet: run \"Ubuntu Desktop - Management\" install-tools first"
  check() { # label, command...
    local label="$1"; shift
    if out="$(in_desktop "$@" 2>&1)"; then note "Desktop $label: OK"; else failed+=("$label"); note "Desktop $label: **failed**"; tail -n 15 <<<"$out"; fi
  }
  check "pip install" sh -c 'd=$(mktemp -d) && python3 -m venv "$d" && "$d/bin/pip" install --quiet --no-deps anyio && rm -rf "$d"'
  check "npm install" sh -c 'd=$(mktemp -d) && cd "$d" && npm install --silent --no-audit --no-fund is-number && rm -rf "$d"'
  check "apt-get install" sh -c 'apt-get update -q >/dev/null && apt-get install -y -q --reinstall tree >/dev/null'
  check "terraform init" runuser -u desktop -- env HOME=/home/desktop sh -c 'd=$(mktemp -d) && cd "$d" && printf "terraform {\n  required_providers {\n    null = { source = \"hashicorp/null\" }\n  }\n}\n" > main.tf && terraform init -input=false -no-color >/dev/null && rm -rf "$d"'
  local hits
  hits="$(k logs "$pod" -c cache --since-time="$since" 2>/dev/null | python3 -c '
import json, sys
seen = {}
for line in sys.stdin:
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if e.get("event") == "tool_cache_mirror" and e.get("status") == 200:
        kind = e.get("path", "/").split("/")[1]
        seen[kind] = seen.get(kind, 0) + 1
print(" ".join(f"{k}={v}" for k, v in sorted(seen.items())))')"
  note "Cache hits from the desktop: ${hits:-none}"
  for kind in pypi npm apt terraform; do
    [[ " $hits" == *" $kind="* ]] || failed+=("no $kind hits in the cache log")
  done
  [[ ${#failed[@]} == 0 ]] || fail "not through the cache: ${failed[*]}"
  note "Verified: the desktop installs through the cache (pip, npm, apt, Terraform). Then run \"Ubuntu Desktop - Management\" tools-status, restart (confirm yes), status, and check RDP and Remote Control."
}

# ---- remove-old ---------------------------------------------------------------------------------------------------
remove_old() {
  echo "### Remove the old cache (jithendar)" >> "$summary"
  [[ "${CONFIRM:-}" == yes ]] || fail "remove-old deletes the old cache and its 10Gi volume: run it again with confirm set to yes"
  installed && [[ -n "$(cache_pod)" ]] || fail "the new cache is not running: not removing the old one"
  # Every object of the old manifest (jithendar.com dea3d13:kubernetes/seo-agent-45-lab-tool-cache.yaml) and its Secret.
  local objects=("deployment/$old_name" "service/$old_name" "service/$old_name-metrics" "networkpolicy/$old_name" \
    "pvc/$old_name" "secret/$old_name-r2")
  ko get scaledobject.keda.sh "$old_name" >/dev/null 2>&1 && objects=("scaledobject.keda.sh/$old_name" "${objects[@]}")
  ko delete --ignore-not-found --wait=true --timeout=180s "${objects[@]}"
  note "Deleted in $old_ns: ${objects[*]}"
  local left
  left="$(ko get deploy,svc,pvc,secret,networkpolicy -o name 2>/dev/null | grep -E "/$old_name(-r2|-metrics)?$" || true)"
  [[ -z "$left" ]] || fail "still there: $left"
  note "Nothing named $old_name is left in $old_ns. Its released volume's folder stays on worker-3 (nothing ran on that node)."
}

restart() {
  installed || fail "the new cache is not installed"
  k rollout restart "deployment/$name" >/dev/null
  wait_ready
  sleep 20
  note "Restarted; R2: $(r2_log "$(cache_pod)")"
}

case "${1:-}" in
  status) status ;;
  copy-data) copy_data ;;
  restart) restart ;;
  verify) verify ;;
  remove-old) remove_old ;;
  *) sed -n '2,22p' "$0" >&2; exit 2 ;;
esac
