#!/usr/bin/env bash
# Puts the RDP access decision on the Istio gateway, or checks that it is there, and fails when it is not.
#
#   RDP_MODE=<mode> RDP_LIST='<JSON list>' rdp-access.sh apply   Update IP allow-list (update-ip-allow-list.yml)
#   RDP_MODE=<mode> RDP_LIST='<JSON list>' rdp-access.sh check   Create Contabo k3s, after its infrastructure apply
#
# RDP_MODE and RDP_LIST come from `allow-list.py rdp-access` (disabled, file, secret, admin or none). The gateway's
# controls are the ones the chart deploy/minikube/ubuntu-desktop renders in namespace istio-ingress:
#   AuthorizationPolicy ubuntu-desktop-rdp-allowlist   DENY on port 3389 for every client outside the list; with
#                                                       "disabled", DENY on port 3389 for every client
#   Gateway ubuntu-desktop-rdp                          the listener on 3389 (there only with a list)
# apply rewrites the policy's rules and nothing else, reads them back, and fails unless they are what was written.
# The listener comes and goes only with the infrastructure apply (Terraform, the chart); check confirms the state
# that apply should have left.
#
# Result (stdout "result: ...", step output rdp-result in $GITHUB_OUTPUT, and the job summary, when they exist):
#   applied        the list is on the gateway (read back)
#   revoked        "disabled": the policy now denies every client on 3389 (read back)
#   off            "disabled" or no list, and the gateway has no listener on 3389 (and no policy that allows anyone)
#   needs-apply    a list was written to the policy, but the gateway has no listener yet: run the infrastructure apply
#   unchanged      missing configuration: nothing was written, the previous policy is still in place (exit 1)
#   failed         the gateway could not be read or written, or does not hold what was written (exit 1)
# Exit 0 only when the gateway holds the decision. Addresses are never printed: the run logs are public.
set -euo pipefail

action="${1:-}"
mode="${RDP_MODE:-}"
list="${RDP_LIST:-[]}"
ns="${RDP_NAMESPACE:-istio-ingress}"
policy="${RDP_POLICY:-ubuntu-desktop-rdp-allowlist}"
gateway="${RDP_GATEWAY:-ubuntu-desktop-rdp}"

# The policy's rules for each decision: the same shape as templates/authorizationpolicy.yaml renders
# (tests/test_rdp_access.py renders the chart and compares).
allow_rules='[{"to": [{"operation": {"ports": ["3389"]}}], "from": [{"source": {"notRemoteIpBlocks": $ips}}]}]'
deny_rules='[{"to": [{"operation": {"ports": ["3389"]}}]}]'

result() {
  echo "result: $1"
  [[ -z "${GITHUB_OUTPUT:-}" ]] || echo "rdp-result=$1" >> "$GITHUB_OUTPUT"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || echo "- Direct RDP ($mode): **$1**. $2" >> "$GITHUB_STEP_SUMMARY"
  echo "$2"
}

die() {  # die <result> <message>
  echo "::error::$2"
  result "$1" "$2"
  exit 1
}

case "$action" in apply|check) ;; *) echo "usage: RDP_MODE=... RDP_LIST=... $0 apply|check" >&2; exit 2 ;; esac
case "$mode" in
  disabled|none) expected="$(jq -cnS "$deny_rules")" ;;
  file|secret|admin)
    jq -e 'type == "array" and length > 0 and all(type == "string")' <<<"$list" >/dev/null \
      || die failed "RDP mode $mode needs a non-empty list"
    expected="$(jq -cnS --argjson ips "$list" "$allow_rules")" ;;
  *) echo "::error::RDP_MODE must be disabled, file, secret, admin or none (from allow-list.py rdp-access)"; exit 2 ;;
esac

if [[ "$mode" == none && "$action" == apply ]]; then
  die unchanged "No RDP list and no explicit off switch: contabo-k3s/ip-allow-list.json \"rdp\", secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS and the admin list give no address. Missing configuration is not a revocation, so $policy was NOT changed and whoever it allowed before is still allowed. To revoke direct RDP, set \"rdp\": \"disabled\" in contabo-k3s/ip-allow-list.json; to allow addresses, list them there."
fi
[[ "$mode" != admin ]] \
  || echo "::notice::The RDP list is a fallback: the IPv4 entries of the admin list, because contabo-k3s/ip-allow-list.json \"rdp\" and secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS are empty. An empty \"rdp\" list does not turn RDP off; \"rdp\": \"disabled\" does."

# Both reads must succeed: a gateway that cannot be read is never taken as one without RDP.
object="$(kubectl -n "$ns" get authorizationpolicies.security.istio.io "$policy" -o json --ignore-not-found)" \
  || die failed "$policy could not be read; nothing was changed"
listener="$(kubectl -n "$ns" get gateways.networking.istio.io "$gateway" -o name --ignore-not-found)" \
  || die failed "Gateway $gateway could not be read"
# Compared with sorted keys: the API server returns a custom resource's fields in its own order.
rules() { jq -cS '.spec.rules // []' <<<"$1"; }

if [[ -z "$object" ]]; then
  # No policy: only safe when there is no listener either.
  [[ -z "$listener" ]] \
    || die failed "Gateway $gateway listens on 3389 but $policy is missing, so nothing filters RDP clients. Run Create Contabo k3s, apply, scope \"infrastructure only\", which renders both."
  case "$mode" in
    disabled|none) result off "The gateway has no listener on 3389 and no RDP policy: direct RDP is off." ;;
    *) echo "::warning::Direct RDP is off on the cluster (no listener on 3389): run Create Contabo k3s, apply, scope \"infrastructure only\" once to turn it on (after that apply: the desktop's release is not installed yet)"
       result needs-apply "Nothing was written: the gateway has no RDP policy or listener yet." ;;
  esac
  exit 0
fi

if [[ "$action" == apply && "$(rules "$object")" != "$expected" ]]; then
  # kubectl replace sends the object's resourceVersion: a concurrent change fails instead of being overwritten.
  jq --argjson rules "$expected" '.spec.rules = $rules' <<<"$object" | kubectl replace -f - >/dev/null \
    || die failed "$policy could not be updated, so the gateway still holds its previous RDP rules"
  object="$(kubectl -n "$ns" get authorizationpolicies.security.istio.io "$policy" -o json --ignore-not-found)" \
    || die failed "$policy could not be read back after the update"
  [[ -n "$object" ]] || die failed "$policy disappeared after the update"
fi

if [[ "$(rules "$object")" != "$expected" ]]; then
  case "$mode" in
    disabled|none) die failed "$policy does not deny every client on 3389: RDP access was NOT revoked" ;;
    *) die failed "$policy does not hold the RDP list that was written" ;;
  esac
fi

case "$mode" in
  disabled|none)
    if [[ -z "$listener" ]]; then
      result off "The gateway has no listener on 3389, and $policy denies every client there."
    else
      [[ "$action" == apply ]] \
        || die failed "Gateway $gateway still listens on 3389 after the infrastructure apply"
      result revoked "$policy now denies every client on 3389. The next Create Contabo k3s (infrastructure) also removes the listener and keeps this policy."
    fi ;;
  *)
    if [[ -n "$listener" ]]; then
      result applied "$policy allows $(jq length <<<"$list") entries on 3389."
    else
      echo "::warning::$policy holds the list, but the gateway has no listener on 3389: run Create Contabo k3s, apply, scope \"infrastructure only\" once to turn direct RDP on"
      result needs-apply "The list is in $policy; the listener comes with the infrastructure apply."
    fi ;;
esac
