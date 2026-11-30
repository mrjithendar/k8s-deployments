#!/usr/bin/env bash
# Makes sure Grafana has the org "Public" that var.grafana_public sends anonymous visitors to
# (minikube-infrastructure/grafana.tf, docs/grafana-public.md step 3): creates it when missing, prints its id.
#
#   scripts/grafana/public-org.sh               # prints the org's id
#   scripts/grafana/public-org.sh --expect 2    # and fails unless that id is 2 (grafana_public.org_id)
#
# Grafana must be running. While var.grafana_public names an org that does not exist yet, Grafana does not start:
# apply without it first. Logs in as Grafana's admin, from Secret monitoring/monitoring-auth, through a port-forward
# (the gateway only lets Cloudflare reach /grafana). Uses the current kubectl context (or KUBECONFIG).
set -euo pipefail

expect=""
case "${1:-}" in
  --expect) expect="${2:?--expect needs the org id}" ;;
  "") ;;
  *) echo "usage: $0 [--expect <org id>]" >&2; exit 2 ;;
esac

ns=monitoring
port="${GRAFANA_LOCAL_PORT:-13000}"
user="$(kubectl --request-timeout=20s -n "$ns" get secret monitoring-auth -o jsonpath='{.data.username}' | base64 -d)"
pass="$(kubectl --request-timeout=20s -n "$ns" get secret monitoring-auth -o jsonpath='{.data.password}' | base64 -d)"
[[ -n "$user" && -n "$pass" ]] || { echo "Secret $ns/monitoring-auth has no username or password" >&2; exit 1; }

log="$(mktemp)"
kubectl -n "$ns" port-forward svc/grafana "$port:80" >"$log" 2>&1 &
forward=$!
trap 'kill "$forward" 2>/dev/null || true; rm -f "$log" "$log.body"' EXIT

base="http://127.0.0.1:$port/grafana/api"
for attempt in $(seq 1 30); do
  curl -sf -o /dev/null --max-time 5 "$base/health" && break
  kill -0 "$forward" 2>/dev/null || { echo "kubectl port-forward to svc/grafana stopped:" >&2; cat "$log" >&2; exit 1; }
  [[ "$attempt" -lt 30 ]] || { echo "Grafana did not answer on the port-forward for 30 s" >&2; exit 1; }
  sleep 1
done

# The login goes to curl as a config file on stdin, not on its command line (ps).
quote() { local v="${1//\\/\\\\}"; printf '"%s"' "${v//\"/\\\"}"; }
api() {
  printf 'user = %s\n' "$(quote "$user:$pass")" \
    | curl -sS --max-time 20 -K - -H 'Content-Type: application/json' -o "$log.body" -w '%{http_code}' "$@"
}

code="$(api "$base/orgs/name/Public")"
case "$code" in
  200) id="$(jq -r '.id' "$log.body")"; echo "Grafana org Public exists: id $id" >&2 ;;
  404)
    code="$(api -X POST -d '{"name":"Public"}' "$base/orgs")"
    [[ "$code" == 200 ]] || { echo "Creating the org Public answered $code: $(cat "$log.body")" >&2; exit 1; }
    id="$(jq -r '.orgId' "$log.body")"
    echo "Grafana org Public created: id $id" >&2 ;;
  401)
    echo "Grafana refused the login of Secret $ns/monitoring-auth (401). Grafana keeps the admin password it was first" \
      "started with: put that one in the Secret, or reset it in Grafana (Administration > Users > admin)." >&2
    exit 1 ;;
  *) echo "Looking up the org Public answered $code: $(cat "$log.body")" >&2; exit 1 ;;
esac

if [[ -n "$expect" && "$id" != "$expect" ]]; then
  echo "The org Public has id $id, but grafana_public.org_id is $expect: set org_id = $id in the variables file" >&2
  exit 1
fi
echo "$id"
