#!/usr/bin/env bash
# The linux-lab worker, read from the Contabo account: the one server in the query's region whose display name in the
# control panel is exactly the query's display_name ("linux-lab"). Terraform runs this at every plan when
# var.lab_worker is set (data "external" "lab_worker" in terraform/lab_worker.tf). It only reads: Terraform never takes
# this server over or reinstalls it (it is the personal desktop VPS); it only puts it in the k3s private network when
# var.lab_worker.private_network is true.
#
# stdin:  {"region": "EU", "display_name": "linux-lab"}
# stdout: {"matches": "1", "instance_id": "201234567", "status": "running", "data_center": "...", "cancelled": "false"}
#         (Terraform needs string values; with no match or several, matches says how many and the rest are empty.)
# Needs curl, jq, uuidgen and the CNTB_* credentials (contabo-api.sh). It prints no server name (vmiNNNNNNN) and no
# address: a name resolves to the server's address, and the workflow's logs are public.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=contabo-api.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/contabo-api.sh"

query="$(cat)"
contabo_require
token="$(contabo_token)"

servers='[]'
page=1
while :; do
  answer="$(contabo_get "$token" /v1/compute/instances page="$page" size=100)"
  servers="$(jq -c --argjson answer "$answer" '. + $answer.data' <<<"$servers")"
  [[ "$page" -lt "$(jq -r '._pagination.totalPages // 1' <<<"$answer")" ]] || break
  page=$((page + 1))
done

jq -c --argjson q "$query" '
  [.[] | select((.region | ascii_downcase) == ($q.region | ascii_downcase)
                and (.displayName // "") == $q.display_name)] as $found
  | if ($found | length) == 1 then
      $found[0] | {matches: "1", instance_id: (.instanceId | tostring), status: (.status // ""),
                   data_center: (.dataCenter // ""), cancelled: (((.cancelDate // "") != "") | tostring)}
    else
      {matches: ($found | length | tostring), instance_id: "", status: "", data_center: "", cancelled: "false"}
    end
' <<<"$servers"
