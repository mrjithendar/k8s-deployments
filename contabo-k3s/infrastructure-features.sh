#!/usr/bin/env bash
# The Infrastructure job's optional features (create-contabo-k3s.yml): Tempo, PostgreSQL backups and Cloudflare Access
# on this cluster, each on once its values are set in environment contabo-k3s, off while none of them is. Nothing is
# set in a file: the R2 keys are secrets, and bucket names, retention and Access ids are the owner's choice.
#
#   Tempo (traces in R2, in place of Jaeger)       variables TEMPO_R2_BUCKET, TEMPO_RETENTION (e.g. 720h)
#                                                  secrets   TEMPO_R2_ACCESS_KEY_ID, TEMPO_R2_SECRET_ACCESS_KEY
#   PostgreSQL backups (base backups + WAL in R2)  variables POSTGRES_BACKUP_R2_BUCKET, POSTGRES_BACKUP_RETENTION
#                                                            (optional: unset, the variable's default, 14d)
#                                                  secrets   POSTGRES_BACKUP_R2_ACCESS_KEY_ID,
#                                                            POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY
#   Cloudflare Access on the admin tools           variables CLOUDFLARE_ACCESS_TEAM_DOMAIN, CLOUDFLARE_ACCESS_AUDIENCES
#                                                            (AUD tags, comma separated)
#   The Kubernetes MCP server (jithendar.com/k3s-mcp, variable K8S_MCP_ACCESS_AUD: the AUD tag of its own Access
#   docs/k8s-mcp.md)                               application, Managed OAuth on). Needs Cloudflare Access above.
#   The R2 account: variable CLOUDFLARE_ACCOUNT_ID, or else contabo-k3s/terraform/nodes.auto.tfvars's cloudflare one.
#
# For a feature with all its values, this checks the R2 keys against the bucket (list, write, delete one object:
# backups with keys that cannot write fill the node's disk with WAL), writes its Secret (scripts/tempo/r2-secret.sh,
# scripts/postgres/backup-secret.sh) and appends its TF_VAR_* to $GITHUB_ENV for the plan and apply after it. Some
# values without the others stop the job and name the missing ones. A summary goes to $GITHUB_STEP_SUMMARY.
#
# Runs with the cluster's kubeconfig (KUBECONFIG) and the aws CLI. Every check comes first: nothing is written while
# any feature has a problem.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd -- "$here/.." && pwd)"
out="${GITHUB_ENV:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

problems=()
rows=()

# all|none|"some: <missing names>" for the names given.
completeness() {
  local set=() missing=() name
  for name in "$@"; do
    if [[ -n "${!name:-}" ]]; then set+=("$name"); else missing+=("$name"); fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then echo all
  elif [[ ${#set[@]} -eq 0 ]]; then echo none
  else echo "some: ${missing[*]}"; fi
}

account="${CLOUDFLARE_ACCOUNT_ID:-}"
if [[ -z "$account" ]]; then
  account="$(sed -nE 's/^[[:space:]]*account_id[[:space:]]*=[[:space:]]*"([0-9a-f]{32})".*/\1/p' \
    "$repo/contabo-k3s/terraform/nodes.auto.tfvars" | head -n 1)"
fi
[[ -z "$account" ]] || echo "::add-mask::$account"

# R2 with one feature's keys (from the environment: never on aws's command line), not the job's AWS session.
r2() {
  local key="$1" secret="$2"; shift 2
  env -u AWS_SESSION_TOKEN -u AWS_PROFILE AWS_ACCESS_KEY_ID="$key" AWS_SECRET_ACCESS_KEY="$secret" \
    AWS_REGION=auto AWS_DEFAULT_REGION=auto \
    AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required \
    aws --endpoint-url "https://$account.r2.cloudflarestorage.com" s3api "$@"
}

# Lists, writes and deletes one object in the bucket with the keys; one line saying why not, if not.
r2_check() {
  local label="$1" bucket="$2" key="$3" secret="$4" object body error
  object=".access-check/$(date +%s)-$RANDOM"
  body="$(mktemp)"; echo "written by create-contabo-k3s.yml, deleted right after" > "$body"
  if ! error="$(r2 "$key" "$secret" list-objects-v2 --bucket "$bucket" --max-keys 1 2>&1 >/dev/null)"; then
    problems+=("$label: R2 refused to list bucket $bucket with its keys: $(tail -n 1 <<<"$error")")
  elif ! error="$(r2 "$key" "$secret" put-object --bucket "$bucket" --key "$object" --body "$body" 2>&1 >/dev/null)"; then
    problems+=("$label: R2 refused to write to bucket $bucket with its keys (an \"Object Read & Write\" token for it?): $(tail -n 1 <<<"$error")")
  elif ! error="$(r2 "$key" "$secret" delete-object --bucket "$bucket" --key "$object" 2>&1 >/dev/null)"; then
    problems+=("$label: R2 refused to delete from bucket $bucket with its keys: $(tail -n 1 <<<"$error")")
  fi
  rm -f "$body"
}

# Tempo.
tempo_names=(TEMPO_R2_BUCKET TEMPO_RETENTION TEMPO_R2_ACCESS_KEY_ID TEMPO_R2_SECRET_ACCESS_KEY)
tempo="$(completeness "${tempo_names[@]}")"
case "$tempo" in
  none) rows+=("| Tempo | off: set ${tempo_names[*]} |") ;;
  some:*) problems+=("Tempo: not set in environment contabo-k3s: ${tempo#some: }") ;;
  all)
    [[ -n "$account" ]] || problems+=("Tempo: no R2 account id (variable CLOUDFLARE_ACCOUNT_ID)")
    [[ -z "$account" ]] || r2_check Tempo "$TEMPO_R2_BUCKET" "$TEMPO_R2_ACCESS_KEY_ID" "$TEMPO_R2_SECRET_ACCESS_KEY" ;;
esac

# PostgreSQL backups. The Secret goes into postgres-db, which the stack makes: on a new cluster a plan comes before it.
backup_names=(POSTGRES_BACKUP_R2_BUCKET POSTGRES_BACKUP_R2_ACCESS_KEY_ID POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY)
backups="$(completeness "${backup_names[@]}")"
case "$backups" in
  none)
    [[ -z "${POSTGRES_BACKUP_RETENTION:-}" ]] || problems+=("PostgreSQL backups: POSTGRES_BACKUP_RETENTION is set without ${backup_names[*]}")
    rows+=("| PostgreSQL backups | off: set ${backup_names[*]} (and POSTGRES_BACKUP_RETENTION, or 14d) |") ;;
  some:*) problems+=("PostgreSQL backups: not set in environment contabo-k3s: ${backups#some: }") ;;
  all)
    [[ -n "$account" ]] || problems+=("PostgreSQL backups: no R2 account id (variable CLOUDFLARE_ACCOUNT_ID)")
    if [[ -n "${TEMPO_R2_BUCKET:-}" && "$TEMPO_R2_BUCKET" == "$POSTGRES_BACKUP_R2_BUCKET" ]]; then
      problems+=("PostgreSQL backups: bucket $POSTGRES_BACKUP_R2_BUCKET is Tempo's too; each needs its own (Tempo deletes what it did not write)")
    fi
    [[ -z "$account" ]] || r2_check "PostgreSQL backups" "$POSTGRES_BACKUP_R2_BUCKET" \
      "$POSTGRES_BACKUP_R2_ACCESS_KEY_ID" "$POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY" ;;
esac

# Cloudflare Access.
access_names=(CLOUDFLARE_ACCESS_TEAM_DOMAIN CLOUDFLARE_ACCESS_AUDIENCES)
access="$(completeness "${access_names[@]}")"
case "$access" in
  none) rows+=("| Cloudflare Access | off: set ${access_names[*]} |") ;;
  some:*) problems+=("Cloudflare Access: not set in environment contabo-k3s: ${access#some: }") ;;
  all)
    audiences="$(jq -cn --arg v "$CLOUDFLARE_ACCESS_AUDIENCES" '$v | split("[,\\s]+"; null) | map(select(length > 0))')"
    for aud in $(jq -r '.[]' <<<"$audiences"); do echo "::add-mask::$aud"; done ;;
esac

# The Kubernetes MCP server: its own Access application's AUD tag, and Access itself (the team domain) on.
if [[ -z "${K8S_MCP_ACCESS_AUD:-}" ]]; then
  rows+=("| Kubernetes MCP server | off: set K8S_MCP_ACCESS_AUD (docs/k8s-mcp.md) |")
  mcp=none
elif [[ "$access" != all ]]; then
  problems+=("Kubernetes MCP server: needs Cloudflare Access too (CLOUDFLARE_ACCESS_TEAM_DOMAIN, CLOUDFLARE_ACCESS_AUDIENCES)")
elif [[ ! "$K8S_MCP_ACCESS_AUD" =~ ^[0-9a-f]{64}$ ]]; then
  problems+=("Kubernetes MCP server: K8S_MCP_ACCESS_AUD is not an AUD tag (64 lowercase hex digits)")
else
  echo "::add-mask::$K8S_MCP_ACCESS_AUD"
  mcp=all
fi

if [[ ${#problems[@]} -gt 0 ]]; then
  for p in "${problems[@]}"; do echo "::error::$p"; done
  exit 1
fi

# Everything checked: write the Secrets and hand the values to Terraform.
if [[ "$tempo" == all ]]; then
  R2_ACCESS_KEY_ID="$TEMPO_R2_ACCESS_KEY_ID" R2_SECRET_ACCESS_KEY="$TEMPO_R2_SECRET_ACCESS_KEY" \
    bash "$repo/scripts/tempo/r2-secret.sh" >/dev/null
  jq -rcn --arg a "$account" --arg b "$TEMPO_R2_BUCKET" --arg r "$TEMPO_RETENTION" \
    '"TF_VAR_tempo=" + ({account_id: $a, bucket: $b, retention: $r} | tojson)' >> "$out"
  rows+=("| Tempo | on: bucket \`$TEMPO_R2_BUCKET\`, traces kept $TEMPO_RETENTION |")
  echo "Tempo: on (Secret observability/tempo-r2 written)"
fi
if [[ "$backups" == all ]]; then
  if kubectl --request-timeout=20s get namespace postgres-db -o name >/dev/null 2>&1; then
    R2_ACCESS_KEY_ID="$POSTGRES_BACKUP_R2_ACCESS_KEY_ID" R2_SECRET_ACCESS_KEY="$POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY" \
      bash "$repo/scripts/postgres/backup-secret.sh" >/dev/null
    jq -rcn --arg a "$account" --arg b "$POSTGRES_BACKUP_R2_BUCKET" --arg r "${POSTGRES_BACKUP_RETENTION:-}" \
      '"TF_VAR_postgres_backups=" + ({account_id: $a, bucket: $b} + (if $r == "" then {} else {retention: $r} end) | tojson)' >> "$out"
    rows+=("| PostgreSQL backups | on: bucket \`$POSTGRES_BACKUP_R2_BUCKET\`, kept ${POSTGRES_BACKUP_RETENTION:-14d} |")
    echo "PostgreSQL backups: on (Secret postgres-db/postgres-backup-r2 written)"
  else
    rows+=("| PostgreSQL backups | next apply: namespace postgres-db does not exist yet |")
    echo "::notice::PostgreSQL backups turn on at the apply that creates namespace postgres-db"
  fi
fi
if [[ "$access" == all ]]; then
  jq -rcn --arg d "$CLOUDFLARE_ACCESS_TEAM_DOMAIN" --argjson a "$audiences" \
    '"TF_VAR_cloudflare_access=" + ({team_domain: $d, audiences: $a} | tojson)' >> "$out"
  rows+=("| Cloudflare Access | on: \`$CLOUDFLARE_ACCESS_TEAM_DOMAIN\`, $(jq length <<<"$audiences") application(s) |")
  echo "Cloudflare Access: on"
fi

if [[ "${mcp:-none}" == all ]]; then
  jq -rcn --arg a "$K8S_MCP_ACCESS_AUD" '"TF_VAR_k8s_mcp=" + ({access_audience: $a} | tojson)' >> "$out"
  rows+=("| Kubernetes MCP server | on: https://jithendar.com/k3s-mcp |")
  echo "Kubernetes MCP server: on"
fi

{ echo '### Optional features'; echo '| Feature | State |'; echo '|---|---|'; printf '%s\n' "${rows[@]}"; } >> "$summary"
