#!/usr/bin/env bash
# Prints the instance id of Contabo servers, for the instance_id fields of terraform/nodes.auto.tfvars. The control
# panel shows a server's name (vmiNNNNNNN); Terraform needs its instance id, a different number.
#   contabo-k3s/instance-ids.sh vmi1234567 vmi1234568    # these servers
#   contabo-k3s/instance-ids.sh                          # every server in the account
# Needs curl, jq and the Contabo API credentials (the values of the workflow's CONTABO_* secrets):
#   CNTB_OAUTH2_CLIENT_ID, CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER, CNTB_OAUTH2_PASS
set -euo pipefail

for v in CNTB_OAUTH2_CLIENT_ID CNTB_OAUTH2_CLIENT_SECRET CNTB_OAUTH2_USER CNTB_OAUTH2_PASS; do
  [[ -n "${!v:-}" ]] || { echo "Set $v (Contabo Customer Control Panel, Account → Security / API)." >&2; exit 1; }
done
for tool in curl jq uuidgen; do
  command -v "$tool" >/dev/null || { echo "Missing $tool on PATH." >&2; exit 1; }
done

# Credentials and token travel on stdin and in a header file, never on a command line another user could read.
token="$(jq -rn '"grant_type=password&client_id=\(env.CNTB_OAUTH2_CLIENT_ID | @uri)"
  + "&client_secret=\(env.CNTB_OAUTH2_CLIENT_SECRET | @uri)&username=\(env.CNTB_OAUTH2_USER | @uri)"
  + "&password=\(env.CNTB_OAUTH2_PASS | @uri)"' \
  | curl -fsS --data @- "${CNTB_OAUTH2_TOKEN_URL:-https://auth.contabo.com/auth/realms/contabo/protocol/openid-connect/token}" \
  | jq -r '.access_token // empty')"
[[ -n "$token" ]] || { echo "Contabo refused the credentials." >&2; exit 1; }

servers="$(curl -fsS -G "${CNTB_API:-https://api.contabo.com}/v1/compute/instances" --data-urlencode size=100 \
  -H @<(printf 'Authorization: Bearer %s\nx-request-id: %s\n' "$token" "$(uuidgen)"))"

printf 'NAME\tINSTANCE_ID\tDISPLAY_NAME\tPRODUCT\tREGION\tSTATUS\n'
jq -r --args '.data[] | select(($ARGS.positional | length) == 0 or (.name | IN($ARGS.positional[])))
  | [.name, .instanceId, .displayName, .productId, .region, .status] | @tsv' "$@" <<<"$servers"

missing="$(jq -r --args '[.data[].name] as $found | $ARGS.positional - $found | join(" ")' "$@" <<<"$servers")"
[[ -z "$missing" ]] || { echo "Not in this account: $missing" >&2; exit 1; }
