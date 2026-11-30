#!/usr/bin/env bash
# Contabo instance ids by server name. The control panel shows a server's name (vmiNNNNNNN); Terraform needs its
# instance id, a different number.
#   contabo-k3s/instance-ids.sh vmi1234567 vmi1234568    # print these servers' ids
#   contabo-k3s/instance-ids.sh                          # print every server in the account
#   contabo-k3s/instance-ids.sh --resolve <tfvars file>  # replace every instance_id = "vmiNNNNNNN" in the file with
#                                                        # the server's id (reconcile.sh and the workflow run this,
#                                                        # so nodes.auto.tfvars can keep the names)
# Needs curl, jq, uuidgen and the Contabo API credentials (the values of the workflow's CONTABO_* secrets):
#   CNTB_OAUTH2_CLIENT_ID, CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER, CNTB_OAUTH2_PASS
set -euo pipefail

resolve=""
if [[ "${1:-}" == --resolve ]]; then
  resolve="${2:?Usage: instance-ids.sh --resolve <tfvars file>}"
  names=()
  while IFS= read -r name; do names+=("$name"); done \
    < <(grep -oE 'instance_id[[:space:]]*=[[:space:]]*"vmi[0-9]+"' "$resolve" | grep -oE 'vmi[0-9]+' | sort -u)
  [[ ${#names[@]} -gt 0 ]] || exit 0 # only ids already: nothing to look up
  set -- "${names[@]}"
fi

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

missing="$(jq -r --args '[.data[].name] as $found | $ARGS.positional - $found | join(" ")' "$@" <<<"$servers")"
[[ -z "$missing" ]] || { echo "Not in this Contabo account: $missing" >&2; exit 1; }

if [[ -n "$resolve" ]]; then
  # Names only go to the file, not to the output: a server's name resolves to its address.
  updated="$(cat "$resolve")"
  for name in "$@"; do
    id="$(jq -r --arg name "$name" '.data[] | select(.name == $name) | .instanceId' <<<"$servers")"
    updated="${updated//\"$name\"/\"$id\"}"
  done
  printf '%s\n' "$updated" > "$resolve"
  echo "Looked up the instance ids of $# server(s) named in $(basename "$resolve")."
  exit 0
fi

printf 'NAME\tINSTANCE_ID\tDISPLAY_NAME\tPRODUCT\tREGION\tSTATUS\n'
jq -r --args '.data[] | select(($ARGS.positional | length) == 0 or (.name | IN($ARGS.positional[])))
  | [.name, .instanceId, .displayName, .productId, .region, .status] | @tsv' "$@" <<<"$servers"
