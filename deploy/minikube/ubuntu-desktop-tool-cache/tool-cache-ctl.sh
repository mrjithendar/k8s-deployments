#!/usr/bin/env bash
# The desktop's tool cache (KAN-255: deploy/minikube/ubuntu-desktop-tool-cache, docs/contabo-worker-4-desktop.md, Tool
# cache), run by "Ubuntu Desktop - Tool cache" (.github/workflows/ubuntu-desktop-tool-cache.yml).
#
#   tool-cache-ctl.sh status       the cache (pod, node, Ready, volume, /healthz, what it holds, R2 in the log)
#   tool-cache-ctl.sh restart      a new cache pod (after the R2 Secret changed)
#   tool-cache-ctl.sh verify       Ready on the GUI node (never worker-3), /healthz, the R2 copy in the log, then from the
#                                  desktop: pip, npm, apt-get and terraform init through the cache, and the cache's log
#                                  shows those hits
#
# The volume starts empty: the cache fills it from the internet as tools are asked for (and at start, prefetch). The
# old Lab cache in namespace jithendar and its volume are already gone (deleted by the owner on 2026-12-18).
#
# Writes a summary to $GITHUB_STEP_SUMMARY when it is set. Needs KUBECONFIG.
set -euo pipefail
ns="${CACHE_NAMESPACE:-ubuntu-desktop}"
name="${CACHE_NAME:-tool-cache}"
desktop_pod="${DESKTOP_POD:-ubuntu-desktop-0}"
dir=/var/cache/lab-tools
url="http://$name.$ns.svc.cluster.local:8080"
timeout="${CACHE_TIMEOUT:-600s}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
k() { kubectl --request-timeout=30s -n "$ns" "$@"; }

note() { echo "$*"; echo "- $*" >> "$summary"; }
fail() { echo "::error::$*"; echo "- **Failed:** $*" >> "$summary"; exit 1; }

installed() { k get deployment "$name" >/dev/null 2>&1; }
cache_pod() { k get pod -l "app.kubernetes.io/name=$name" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true; }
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
    note "Cache: not installed (apply minikube-infrastructure, scope infrastructure only)"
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

restart() {
  installed || fail "the new cache is not installed"
  k rollout restart "deployment/$name" >/dev/null
  wait_ready
  sleep 20
  note "Restarted; R2: $(r2_log "$(cache_pod)")"
}

case "${1:-}" in
  status) status ;;
  restart) restart ;;
  verify) verify ;;
  *) sed -n '2,13p' "$0" >&2; exit 2 ;;
esac
