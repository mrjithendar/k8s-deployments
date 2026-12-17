#!/usr/bin/env bash
# Alertmanager's webhook token (deploy/minikube/observability/prometheus/README.md, "Alertmanager"): the same random
# value in Secret monitoring/alertmanager-webhook (Alertmanager sends it as a bearer token) and Secret
# jithendar/jithendar-com-alertmanager (the site's ALERTMANAGER_WEBHOOK_TOKEN). Until both hold it, every alert fails
# to deliver (AlertmanagerNotificationsFailing). The workflow makes it once; it is never printed, typed or kept in Git.
#
#   both exist and match  nothing changes (a rotation is a person's choice: delete both Secrets, run an apply)
#   one exists            its value is copied into the other
#   neither exists        a new value (openssl rand -hex 32) goes into both
#
# Writes only when ACTION=apply; a plan says what an apply would do. The site reads its Secret at start, so its pods
# pick the token up at their next rollout (every moks-cms release); Alertmanager reads its file on each delivery.
set -euo pipefail
action="${ACTION:-plan}"

read_token() { # namespace secret: the token, or nothing
  local data
  data="$(kubectl --request-timeout=20s -n "$1" get secret "$2" -o jsonpath='{.data.token}' 2>/dev/null)" || return 0
  [[ -n "$data" ]] && printf '%s' "$data" | base64 -d 2>/dev/null || true
}

if ! kubectl --request-timeout=20s get namespace jithendar -o name >/dev/null 2>&1; then
  echo "Alertmanager webhook token: namespace jithendar is not here yet; the next apply after the site makes it."
  exit 0
fi

am="$(read_token monitoring alertmanager-webhook)"
site="$(read_token jithendar jithendar-com-alertmanager)"
if [[ -n "$am" && "$am" == "$site" ]]; then
  echo "Alertmanager webhook token: set in both Secrets."
  exit 0
fi

if [[ -n "$am" ]]; then plan="copy Alertmanager's token into jithendar/jithendar-com-alertmanager"
elif [[ -n "$site" ]]; then plan="copy the site's token into monitoring/alertmanager-webhook"
else plan="generate a token and write it into monitoring/alertmanager-webhook and jithendar/jithendar-com-alertmanager"
fi
if [[ "$action" != apply ]]; then
  echo "::notice::Alertmanager webhook token: an apply will $plan."
  exit 0
fi

token="${am:-${site:-$(openssl rand -hex 32)}}"
echo "::add-mask::$token"
for target in monitoring/alertmanager-webhook jithendar/jithendar-com-alertmanager; do
  kubectl -n "${target%%/*}" create secret generic "${target#*/}" --from-file=token=<(printf '%s' "$token") \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done
unset token am site
echo "::notice::Alertmanager webhook token: did $plan. The site uses it from its next rollout."
