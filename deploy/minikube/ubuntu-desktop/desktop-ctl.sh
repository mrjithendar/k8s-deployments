#!/usr/bin/env bash
# Operates the Ubuntu desktop on worker-4 (docs/contabo-worker-4-desktop.md) with kubectl, as the cluster's
# administrator: the "Ubuntu Desktop - Management" workflow and create-contabo-k3s.yml run it. It reads the pod's state
# and counts sessions; it never reads files, windows or history in the desktop.
#
#   desktop-ctl.sh status        pod, node, image, restarts, CPU and memory, volume use, RDP, sessions, Remote Control
#                                (its last line in the pod log), certificate
#   desktop-ctl.sh health-check  status, and fails unless the pod is Ready and RDP answers with TLS only
#   desktop-ctl.sh verify        after an apply: waits for the rollout, then health-check. A stopped desktop (0
#                                replicas) or a missing password Secret is reported, not waited for.
#   desktop-ctl.sh start         scales to 1 and waits until Ready
#   desktop-ctl.sh stop          scales to 0 (open sessions end; programs get SIGTERM first); the volume stays
#   desktop-ctl.sh restart       a rolling restart (open sessions end), then waits until Ready
#
# Writes a summary to $GITHUB_STEP_SUMMARY when it is set. Needs KUBECONFIG.
set -euo pipefail
ns="${DESKTOP_NAMESPACE:-ubuntu-desktop}"
name="${DESKTOP_RELEASE:-ubuntu-desktop}"
pod="$name-0"
timeout="${DESKTOP_TIMEOUT:-600s}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
k() { kubectl --request-timeout=30s -n "$ns" "$@"; }

note() { echo "$*"; echo "- $*" >> "$summary"; }
fail() { echo "::error::$*"; echo "- **Failed:** $*" >> "$summary"; exit 1; }

installed() { k get statefulset "$name" >/dev/null 2>&1; }
replicas() { k get statefulset "$name" -o jsonpath='{.spec.replicas}'; }

# RDP's first exchange (X.224 Connection Request with an RDP negotiation request) for the protocols in $1, through a
# local port-forward; prints the type and value of the server's answer: "2 1" is TLS selected, "3 <code>" a refusal.
# $1 is the requested protocols' first byte as an octal escape: \001 TLS, \000 standard RDP security.
rdp_negotiate() {
  local protocols="$1" port reply
  port=$(( 20000 + RANDOM % 10000 ))
  k port-forward "pod/$pod" "$port:3389" >/dev/null 2>&1 &
  local forward=$!
  for _ in $(seq 20); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep 0.5; done
  reply="$(exec 3<>"/dev/tcp/127.0.0.1/$port"
    printf '\003\000\000\023\016\340\000\000\000\000\000\001\000\010\000%b\000\000\000' "$protocols" >&3
    timeout 10 head -c 19 <&3 | od -An -tu1 | tr -s ' \n' ' ')" || true
  kill "$forward" 2>/dev/null || true
  wait "$forward" 2>/dev/null || true
  # Bytes 12 and 16 (1-based) of the 19-byte answer: the type (2 response, 3 failure) and the protocol or code.
  awk '{print $12, $16}' <<<"$reply"
}

rdp_check() {
  local tls plain
  tls="$(rdp_negotiate '\001')"
  plain="$(rdp_negotiate '\000')"
  [[ "$tls" == "2 1" ]] || fail "RDP did not select TLS (answer: ${tls:-none})"
  [[ "$plain" == 3* ]] || fail "RDP accepted a client without TLS (answer: ${plain:-none})"
  note "RDP: answers, TLS only (a client without TLS is refused)"
}

# The claim and its volume's reclaim policy: Retain keeps the folder on worker-4 even if the claim is deleted.
volume() {
  local claim pv policy
  claim="$(k get pvc -l "app.kubernetes.io/instance=$name" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [[ -n "$claim" ]] || { note "Volume: none yet (made when the pod is first scheduled)"; return 0; }
  pv="$(k get pvc "$claim" -o jsonpath='{.spec.volumeName}')"
  [[ -n "$pv" ]] || { note "Volume: $claim, not bound yet"; return 0; }
  policy="$(kubectl --request-timeout=30s get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null || true)"
  note "Volume: $claim, $(k get pvc "$claim" -o jsonpath='{.status.phase}, {.status.capacity.storage}'), reclaim policy ${policy:-unknown}"
  [[ "$policy" == Retain ]] || echo "::warning::The desktop's volume has reclaim policy ${policy:-unknown}, not Retain: deleting its claim would delete the files"
}

status() {
  echo "### Ubuntu desktop" >> "$summary"
  installed || { note "Not installed: set ubuntu_desktop in minikube-infrastructure/vars/contabo-k3s.tfvars and apply."; return 0; }
  note "Replicas wanted: $(replicas) (0 = stopped)"
  volume
  k get secret "${name}-password" >/dev/null 2>&1 || note "Password Secret ${name}-password: missing (run set-password)"
  if ! k get pod "$pod" >/dev/null 2>&1; then
    note "Pod: none"
    return 0
  fi
  local phase ready nodename image restarts reason
  phase="$(k get pod "$pod" -o jsonpath='{.status.phase}')"
  ready="$(k get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
  nodename="$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  image="$(k get pod "$pod" -o jsonpath='{.status.containerStatuses[0].image}')"
  restarts="$(k get pod "$pod" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
  reason="$(k get pod "$pod" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}{.status.containerStatuses[0].lastState.terminated.reason}')"
  note "Pod: $phase, Ready=${ready:-False}, node ${nodename:-none (Pending)}, restarts ${restarts:-0}${reason:+, last reason $reason}"
  note "Image: ${image:-unknown}"
  if [[ "$phase" == Pending && -z "$nodename" ]]; then
    note "Pending: $(k get events --field-selector "involvedObject.name=$pod,reason=FailedScheduling" -o jsonpath='{.items[-1:].message}' 2>/dev/null || true)"
  fi
  [[ "$ready" == True ]] || return 0
  note "CPU and memory: $(kubectl --request-timeout=30s top pod -n "$ns" "$pod" --no-headers 2>/dev/null | awk '{print $2", "$3}' || echo 'metrics not available')"
  note "Home volume: $(k exec "$pod" -- df -h --output=used,size,pcent /home | tail -1 | awk '{print $1" of "$2" ("$3")"}')"
  note "Open sessions: $(k exec "$pod" -- sh -c 'pgrep -c -x Xorg || true')"
  # The last event Remote Control logged since the pod started ("running", "not signed in ...", "ended ...").
  note "$(k logs "$pod" 2>/dev/null | grep -F 'Remote Control:' | tail -n 1 || true)"
  note "$(k exec "$pod" -- sh -c 'openssl x509 -in /var/lib/desktop/tls/cert.pem -noout -enddate | sed "s/notAfter=/RDP certificate expires /"')"
  note "Backups: none configured yet (docs/contabo-worker-4-desktop.md, Backup and restore)"
}

health_check() {
  status
  installed || fail "the desktop is not installed"
  [[ "$(replicas)" != 0 ]] || fail "the desktop is stopped (run start)"
  [[ "$(k get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]] \
    || fail "pod $pod is not Ready"
  rdp_check
}

wait_ready() {
  k rollout status "statefulset/$name" --timeout="$timeout" || fail "the desktop did not become Ready within $timeout"
}

verify() {
  if ! installed; then
    if grep -q '^  digest: ""' "$(dirname -- "${BASH_SOURCE[0]}")/values.yaml"; then
      echo "::warning::Ubuntu desktop NOT installed: no image digest yet. Merge the digest PR that \"Build Ubuntu desktop image\" opens, then apply again."
    else
      note "Ubuntu desktop: not installed here"
    fi
    return 0
  fi
  if [[ "$(replicas)" == 0 ]]; then
    note "Ubuntu desktop: stopped (0 replicas), as left by the management workflow; not started by this apply"
    return 0
  fi
  if ! k get secret "${name}-password" >/dev/null 2>&1; then
    echo "::warning::Ubuntu desktop installed but NOT running: no password Secret. Run \"Ubuntu Desktop - Management\" with set-password."
    note "Ubuntu desktop: installed, **not running** (no password Secret: run \"Ubuntu Desktop - Management\", set-password)"
    return 0
  fi
  wait_ready
  health_check
  note "Ubuntu desktop: running and answering RDP"
}

case "${1:-}" in
  status) status ;;
  health-check) health_check ;;
  verify) verify ;;
  start)
    installed || fail "the desktop is not installed"
    k scale "statefulset/$name" --replicas=1 >/dev/null
    wait_ready
    health_check ;;
  stop)
    installed || fail "the desktop is not installed"
    k scale "statefulset/$name" --replicas=0 >/dev/null
    k wait --for=delete "pod/$pod" --timeout="$timeout" 2>/dev/null || true
    note "Stopped: 0 replicas. The volume and the files on it are kept." ;;
  restart)
    installed || fail "the desktop is not installed"
    k rollout restart "statefulset/$name" >/dev/null
    wait_ready
    health_check ;;
  *) sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
