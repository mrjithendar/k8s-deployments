#!/usr/bin/env bash
# Checks the lab browser's proxy from the cluster's control-plane node (the firewall lets the cluster's nodes in):
# with the password a website answers and sees an address outside Germany; without it Squid answers 407.
# Used by .github/workflows/lab-us-proxy.yml after an apply and by its scheduled check (KAN-114).
#
#   check-proxy.sh [tries]   tries: how many times to wait 15 s for the first answer (a new VM installs Squid at first
#                            boot); 1 for a quick look.
# Environment: MASTER, PROXY_SERVER, PROXY_USER, PROXY_PASSWORD; the SSH key in ~/.ssh/k3s. CHECK_LEVEL=warning
# reports a failure as a warning (the scheduled check, which repairs before it fails). The password goes to curl on
# stdin, never on a command line.
set -euo pipefail
tries="${1:-40}"
level="${CHECK_LEVEL:-error}"
ssh_master() { ssh -i ~/.ssh/k3s -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 "root@$MASTER" "$@"; }
fail() { echo "::$level::$1"; exit 1; }

country=""
for i in $(seq 1 "$tries"); do
  country="$(printf 'proxy-user = "%s:%s"\n' "$PROXY_USER" "$PROXY_PASSWORD" \
    | ssh_master "curl -sS --max-time 15 -K - -x '$PROXY_SERVER' https://ipinfo.io/country" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ "$country" =~ ^[A-Z]{2}$ ]] && break
  (( i < tries )) && { echo "Waiting for Squid ($i/$tries)"; sleep 15; }
done
[[ "$country" =~ ^[A-Z]{2}$ ]] || fail "The proxy did not answer through the control-plane node"
# Geolocation of Oracle addresses varies (a Hyderabad VM can show as US), so only Germany, the nodes' own country,
# fails: that means the proxy is not in use.
[[ "$country" != DE ]] || fail "Websites see the proxy in Germany: traffic is not going through it"
echo "Websites see the proxy in: $country"

# cloud-init may still restart Squid right after the first answer: wait for it again (000 = no connection).
for i in $(seq 1 12); do
  code="$(ssh_master "curl -sS --max-time 15 -o /dev/null -w '%{http_code}' -x '$PROXY_SERVER' http://example.com/" 2>/dev/null || true)"
  [[ "$code" != 000 ]] && break
  echo "Waiting for Squid to answer again ($i/12)"; sleep 10
done
[[ "$code" == 407 ]] || fail "Without the password the proxy answered $code, not 407"
echo "Proxy answers from: $country; without the password: $code"
