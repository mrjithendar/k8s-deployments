#!/usr/bin/env bash
# Restarts Contabo servers by instance id, through the Contabo API (like Restart in the control panel). Contabo adds a
# server's private network card at a restart; ansible/private-network.yml calls this for a k3s node that is in the
# private network but has no such card yet.
#   contabo-k3s/restart-instance.sh 201234567 ...
# Needs curl, jq, uuidgen and the CNTB_* credentials (contabo-api.sh).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=contabo-api.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/contabo-api.sh"

[[ $# -gt 0 ]] || { echo "Usage: restart-instance.sh <instance id>..." >&2; exit 2; }
for id in "$@"; do
  [[ "$id" =~ ^[0-9]+$ ]] || { echo "Not an instance id: $id" >&2; exit 2; }
done
contabo_require
token="$(contabo_token)"
for id in "$@"; do
  contabo_post "$token" "/v1/compute/instances/$id/actions/restart" >/dev/null
  echo "Restart requested for instance $id."
done
