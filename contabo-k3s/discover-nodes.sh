#!/usr/bin/env bash
# The k3s nodes, read from the Contabo account. Terraform runs this at every plan (data "external" "servers" in
# terraform/nodes.tf): the Contabo provider has no data source that lists servers.
#
# A server is a node when it is in the query's region, is not cancelled, has a plan (product id) that the query's plans
# map to a role (server, agent or lb), and its display name in the control panel is empty, its vmiNNNNNNN name, or
# starts with "<cluster>-". Any other display name keeps a server out of the cluster.
# Its node name is the one Terraform wrote into that display name ("<cluster>-worker-1" is worker-1). A server new to
# the cluster must be running, and gets the lowest free name for its role (master-N, worker-N, lb-N) that no server in
# the account carries, a cancelled one included.
#
# stdin:  {"cluster": "jithendar", "region": "EU", "plans": "{\"V153\": \"server\", \"V166\": \"agent\"}"}
# stdout: {"worker-1": "{\"instance_id\":\"201234567\",\"role\":\"agent\"}", ...}  (Terraform needs string values)
# Needs curl, jq, uuidgen and the CNTB_* credentials (contabo-api.sh). It prints no server names (vmiNNNNNNN): a name
# resolves to the server's address, and the workflow's logs are public.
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
  ($q.plans | fromjson) as $plans
  | ($q.cluster + "-") as $pre
  | {server: "master", agent: "worker", lb: "lb"} as $prefix
  # Names a new server must not get: every one in the account, cancelled servers included (still in the state).
  | [.[] | .displayName // "" | select(startswith($pre)) | ltrimstr($pre)] as $taken
  | [.[] | select((.region | ascii_downcase) == ($q.region | ascii_downcase)
                  and $plans[.productId] != null and (.cancelDate // "") == "")
         | (.displayName // "") as $shown
         | select(($shown | startswith($pre)) or (($shown == "" or $shown == .name) and .status == "running"))]
  | sort_by(.instanceId)
  | reduce .[] as $s ({}; . as $nodes
      | $plans[$s.productId] as $role
      | $prefix[$role] as $p
      | ($s.displayName // "" | if startswith($pre) then ltrimstr($pre) else "" end) as $was
      | (if ($was | test("^\($p)-[0-9]+$")) and ($nodes | has($was) | not) then $was
         else first(range(1; infinite) | "\($p)-\(.)"
                    | select(. as $n | (any($taken[]; . == $n) or ($nodes | has($n))) | not))
         end) as $name
      | $nodes + {($name): ({instance_id: ($s.instanceId | tostring), role: $role} | tojson)})
' <<<"$servers"
