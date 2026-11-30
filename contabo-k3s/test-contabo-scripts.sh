#!/usr/bin/env bash
# Test of discover-nodes.sh and restart-instance.sh against a fake Contabo API (a curl stand-in on PATH): which servers
# become nodes and under which names, over two pages of servers; restarts reach the right servers; and no credential
# reaches curl's command line. Runs anywhere.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat > "$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/argv.log"
url="" header="" prev="" page=1
for arg in "$@"; do
  case "$arg" in http*) url="$arg" ;; page=*) page="${arg#page=}" ;; esac
  [[ "$prev" == -H ]] && header="${arg#@}"
  prev="$arg"
done
case "$url" in
  *openid-connect/token)
    grep -q 'password=p%40ss%20word%21' || exit 22
    echo '{"access_token":"tok-123"}' ;;
  */v1/compute/instances/*/actions/restart)
    grep -q 'Authorization: Bearer tok-123' "$header" || exit 22
    [[ " $* " == *" -X POST "* ]] || exit 22
    id="${url##*/instances/}"
    echo "${id%%/*}" >> "$FAKE_DIR/restarts.log"
    echo '{"data":[]}' ;;
  */v1/compute/instances)
    grep -q 'Authorization: Bearer tok-123' "$header" || exit 22
    cat "$FAKE_DIR/page$page.json" ;;
  *) exit 22 ;;
esac
FAKE
chmod +x "$work/bin/curl"

# Page 1:
#   201 worker-1 already             -> worker-1
#   202 worker-2, cancelled          -> out, but its name stays taken
#   203 new (no display name)        -> worker-3
#   204 master-1 in India            -> out (region), but master-1 stays taken
#   205 new, display name = its name -> master-2
# Page 2:
#   206 named for something else     -> out
#   207 a plan not listed            -> out
#   208 new, still being installed   -> out until it runs
#   209 jithendar-worker-1 again     -> a copy of a name: worker-4
cat > "$work/page1.json" <<'JSON'
{"_pagination":{"page":1,"size":100,"totalPages":2,"totalElements":9},"data":[
 {"name":"vmi0000201","instanceId":201,"displayName":"jithendar-worker-1","productId":"V166","region":"EU","status":"running","cancelDate":""},
 {"name":"vmi0000202","instanceId":202,"displayName":"jithendar-worker-2","productId":"V166","region":"EU","status":"running","cancelDate":"2026-12-31"},
 {"name":"vmi0000203","instanceId":203,"displayName":"","productId":"V166","region":"EU","status":"running"},
 {"name":"vmi0000204","instanceId":204,"displayName":"jithendar-master-1","productId":"V153","region":"IND","status":"running"},
 {"name":"vmi0000205","instanceId":205,"displayName":"vmi0000205","productId":"V153","region":"EU","status":"running","cancelDate":null}]}
JSON
cat > "$work/page2.json" <<'JSON'
{"_pagination":{"page":2,"size":100,"totalPages":2,"totalElements":9},"data":[
 {"name":"vmi0000206","instanceId":206,"displayName":"other-app","productId":"V166","region":"EU","status":"running"},
 {"name":"vmi0000207","instanceId":207,"displayName":"","productId":"V155","region":"EU","status":"running"},
 {"name":"vmi0000208","instanceId":208,"displayName":"","productId":"V166","region":"EU","status":"provisioning"},
 {"name":"vmi0000209","instanceId":209,"displayName":"jithendar-worker-1","productId":"V166","region":"EU","status":"running"}]}
JSON

export FAKE_DIR="$work" PATH="$work/bin:$PATH"
export CNTB_OAUTH2_CLIENT_ID=cid CNTB_OAUTH2_CLIENT_SECRET='s3cr&t' CNTB_OAUTH2_USER='me@example.com' CNTB_OAUTH2_PASS='p@ss word!'
fail() { echo "FAIL: $*" >&2; exit 1; }

query='{"cluster":"jithendar","region":"EU","plans":"{\"V153\":\"server\",\"V166\":\"agent\"}"}'
out="$(bash "$here/discover-nodes.sh" <<<"$query")" || fail "discover-nodes.sh failed"
nodes="$(jq -cS 'map_values(fromjson)' <<<"$out")" || fail "values are not JSON strings: $out"
want='{"master-2":{"instance_id":"205","role":"server"},"worker-1":{"instance_id":"201","role":"agent"},"worker-3":{"instance_id":"203","role":"agent"},"worker-4":{"instance_id":"209","role":"agent"}}'
[[ "$nodes" == "$want" ]] || fail "nodes: got $nodes, want $want"
! grep -q vmi <<<"$out" || fail "the output shows a server name"

# Without credentials it stops, and says why.
! env -u CNTB_OAUTH2_PASS bash "$here/discover-nodes.sh" <<<"$query" 2>"$work/err" >/dev/null || fail "ran without credentials"
grep -q CNTB_OAUTH2_PASS "$work/err" || fail "no word on the missing credential"

restart="$here/restart-instance.sh"
bash "$restart" 201111111 202222222 >/dev/null || fail "restart-instance.sh"
[[ "$(tr '\n' ' ' < "$work/restarts.log")" == "201111111 202222222 " ]] || fail "restarts reached the wrong instances"
! bash "$restart" vmi1111111 2>/dev/null || fail "restart-instance.sh accepted a server name"

! grep -q -E 's3cr|p@ss|tok-123' "$work/argv.log" || fail "a credential was on curl's command line"
echo "discover-nodes.sh and restart-instance.sh OK."
