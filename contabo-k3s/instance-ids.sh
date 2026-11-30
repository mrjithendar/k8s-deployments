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

# shellcheck source-path=SCRIPTDIR source=contabo-api.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/contabo-api.sh"
contabo_require
token="$(contabo_token)"
servers="$(contabo_get "$token" /v1/compute/instances size=100)"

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
