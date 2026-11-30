#!/usr/bin/env bash
# For the workflow "Migrate cluster": one kubeconfig with a context for each cluster of migrate.conf, named as FROM and
# TO there, made from these variables (the workflow takes them from environment cluster-migration):
#
#   FROM_KUBECONFIG, TO_KUBECONFIG   a kubeconfig file's content, self-contained (certificates inline, as in
#                                    kubectl config view --minify --flatten); its current context is used
#   FROM_SSH_USER, TO_SSH_USER       optional: reach that cluster's API through an SSH tunnel to the API server's own
#                                    host, as this user (for an API that answers only a few addresses, like Contabo's)
#   SSH_PRIVATE_KEY                  the key for those tunnels
#
#   cluster-migration/connect.sh [OUT]     writes OUT (default $RUNNER_TEMP/kubeconfig, or ./kubeconfig) and prints
#                                          KUBECONFIG=OUT; with GITHUB_ENV set, adds it there too.
# Nothing secret is printed: under GitHub Actions the API addresses are masked as well. The tunnels stay open in the
# background until the job ends (their process ids are in OUT.tunnels).
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "$0")" && pwd)"
HERE_CONF="${CONF:-$HERE/migrate.conf}"
FROM="$(bash -c '. "$1" >/dev/null; echo "$FROM"' sh "$HERE_CONF")"
TO="$(bash -c '. "$1" >/dev/null; echo "$TO"' sh "$HERE_CONF")"
OUT="${1:-${RUNNER_TEMP:-.}/kubeconfig}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/connect.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

exec 3>&1   # the real output: one() prints its kubeconfig on stdout
die() { echo "::error::$*" >&2; exit 1; }
mask() { [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$1" >&3; }

[ -n "$FROM" ] && [ -n "$TO" ] && [ "$FROM" != "$TO" ] || die "FROM and TO in $HERE_CONF must be two different names"

# one SIDE NAME LOCAL_PORT: prints that cluster's kubeconfig as JSON, its names all set to NAME.
one() {
  local side="$1" name="$2" lport="$3" cfg user server hostport host port json pid t
  cfg="$(printenv "${side}_KUBECONFIG" || true)"
  user="$(printenv "${side}_SSH_USER" || true)"
  [ -n "$cfg" ] || die "${side}_KUBECONFIG is not set (the kubeconfig of $name)"
  printf '%s\n' "$cfg" >"$WORK/$side.yaml"
  json="$(kubectl config view --raw -o json --kubeconfig "$WORK/$side.yaml" 2>"$WORK/err")" \
    || die "${side}_KUBECONFIG is not a kubeconfig: $(head -c 300 "$WORK/err")"
  # The current context (or the only one), with its cluster and user, renamed to NAME.
  json="$(jq --arg n "$name" '
    . as $k
    | (($k["current-context"] // "") | if . != "" then . elif ($k.contexts | length) == 1 then $k.contexts[0].name
       else error("no current context") end) as $c
    | ([$k.contexts[] | select(.name == $c) | .context] | first // error("no context \($c)")) as $ctx
    | {apiVersion: "v1", kind: "Config", "current-context": $n,
       clusters: [{name: $n, cluster: ([$k.clusters[] | select(.name == $ctx.cluster) | .cluster] | first // error("no cluster"))}],
       users: [{name: $n, user: ([$k.users[] | select(.name == $ctx.user) | .user] | first // error("no user"))}],
       contexts: [{name: $n, context: ({cluster: $n, user: $n} + if $ctx.namespace then {namespace: $ctx.namespace} else {} end)}]}
    ' <<<"$json" 2>"$WORK/err")" || die "${side}_KUBECONFIG: $(head -c 300 "$WORK/err")"
  jq -e '(.clusters[0].cluster | has("certificate-authority") | not)
         and (.users[0].user | (has("client-certificate") or has("client-key") or has("tokenFile")) | not)' >/dev/null <<<"$json" \
    || die "${side}_KUBECONFIG points at files: give a self-contained one (kubectl config view --minify --flatten)"

  server="$(jq -r '.clusters[0].cluster.server' <<<"$json")"
  hostport="${server#*://}"; hostport="${hostport%%/*}"
  host="${hostport%:*}"; port="${hostport##*:}"; [ "$port" != "$hostport" ] || port=443
  mask "$host"
  if [ -n "$user" ]; then
    [ -n "${SSH_PRIVATE_KEY:-}" ] || die "${side}_SSH_USER is set, so SSH_PRIVATE_KEY is needed"
    [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "${side}_SSH_USER is not a user name"
    # The tunnel ends on the API server's host and goes to its API there; TLS still checks the API's own name.
    ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
      -o UserKnownHostsFile="$KNOWN_HOSTS" -o ConnectTimeout=20 -o ExitOnForwardFailure=yes \
      -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -E "$OUT.ssh-$side.log" \
      -N -L "127.0.0.1:$lport:127.0.0.1:$port" "$user@$host" </dev/null >/dev/null 2>&1 &
    pid=$!
    for ((t = 0; t < 40; t++)); do
      kill -0 "$pid" 2>/dev/null || die "the SSH tunnel to $name's API server did not open: $(tail -n 3 "$OUT.ssh-$side.log" | sed -E 's/([0-9]{1,3}\.){3}[0-9]{1,3}/x.x.x.x/g')"
      (exec 3<>"/dev/tcp/127.0.0.1/$lport") 2>/dev/null && break
      sleep 0.5
    done
    echo "$pid" >>"$OUT.tunnels"
    json="$(jq --arg s "https://127.0.0.1:$lport" --arg h "$host" \
      '.clusters[0].cluster.server = $s | .clusters[0].cluster["tls-server-name"] = $h' <<<"$json")"
  fi
  printf '%s\n' "$json"
}

KEY="$WORK/ssh-key" KNOWN_HOSTS="$WORK/known_hosts"
if [ -n "${SSH_PRIVATE_KEY:-}" ]; then
  # The tunnels outlive this script, so their key and known hosts live next to OUT, not in WORK.
  KEY="$OUT.ssh-key" KNOWN_HOSTS="$OUT.known_hosts"
  printf '%s\n' "$SSH_PRIVATE_KEY" >"$KEY"
fi
rm -f "$OUT.tunnels"
one FROM "$FROM" 16443 >"$WORK/from.json"
one TO "$TO" 16444 >"$WORK/to.json"
KUBECONFIG="$WORK/from.json:$WORK/to.json" kubectl config view --raw --flatten >"$OUT"
kubectl --kubeconfig "$OUT" config use-context "$FROM" >/dev/null

for c in "$FROM" "$TO"; do
  v="$(kubectl --kubeconfig "$OUT" --context "$c" --request-timeout=20s version -o json 2>"$WORK/err" | jq -r .serverVersion.gitVersion)" \
    || die "cluster $c does not answer: $(sed -E 's/([0-9]{1,3}\.){3}[0-9]{1,3}/x.x.x.x/g' "$WORK/err" | head -c 300)"
  echo "$c: Kubernetes $v"
done
echo "KUBECONFIG=$OUT"
[ -z "${GITHUB_ENV:-}" ] || echo "KUBECONFIG=$OUT" >>"$GITHUB_ENV"
