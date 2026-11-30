#!/usr/bin/env bash
# Test of instance-ids.sh against a fake Contabo API (a curl stand-in on PATH): names are replaced by instance ids,
# ids are left alone, an unknown name fails, and no credential reaches curl's command line. Runs anywhere.
set -euo pipefail
script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/instance-ids.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat > "$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/argv.log"
url="" header="" prev=""
for arg in "$@"; do
  case "$arg" in http*) url="$arg" ;; esac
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
    echo '{"data":[{"name":"vmi1111111","instanceId":201111111,"displayName":"","productId":"V155","region":"IND","status":"running"},
                   {"name":"vmi2222222","instanceId":202222222,"displayName":"","productId":"V155","region":"IND","status":"running"}]}' ;;
  *) exit 22 ;;
esac
FAKE
chmod +x "$work/bin/curl"

export FAKE_DIR="$work" PATH="$work/bin:$PATH"
export CNTB_OAUTH2_CLIENT_ID=cid CNTB_OAUTH2_CLIENT_SECRET='s3cr&t' CNTB_OAUTH2_USER='me@example.com' CNTB_OAUTH2_PASS='p@ss word!'
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$work/nodes.auto.tfvars" <<'TFVARS'
nodes = {
  master-1 = { role = "server", plan = "V153" }
  worker-1 = { role = "agent", instance_id = "vmi1111111" }
  worker-2 = { role = "agent", instance_id = "vmi2222222" }
  worker-3 = { role = "agent", instance_id = "203333333" }
}
TFVARS
out="$(bash "$script" --resolve "$work/nodes.auto.tfvars")"
grep -q 'instance_id = "201111111"' "$work/nodes.auto.tfvars" || fail "worker-1 not resolved"
grep -q 'instance_id = "202222222"' "$work/nodes.auto.tfvars" || fail "worker-2 not resolved"
grep -q 'instance_id = "203333333"' "$work/nodes.auto.tfvars" || fail "an id was changed"
! grep -q vmi "$work/nodes.auto.tfvars" || fail "a name is left"
! grep -q vmi <<<"$out" || fail "the output shows a server name"

# A file with ids only needs no API call (and no credentials).
rm "$work/argv.log"
env -u CNTB_OAUTH2_PASS bash "$script" --resolve "$work/nodes.auto.tfvars" || fail "ids-only file needed the API"
[[ ! -e "$work/argv.log" ]] || fail "ids-only file called the API"

printf 'nodes = { worker-9 = { role = "agent", instance_id = "vmi9999999" } }\n' > "$work/unknown.tfvars"
! bash "$script" --resolve "$work/unknown.tfvars" 2>/dev/null || fail "an unknown name was accepted"

listing="$(bash "$script" vmi2222222)"
grep -q $'vmi2222222\t202222222' <<<"$listing" || fail "listing by name"

restart="$(dirname -- "$script")/restart-instance.sh"
bash "$restart" 201111111 202222222 >/dev/null || fail "restart-instance.sh"
[[ "$(tr '\n' ' ' < "$work/restarts.log")" == "201111111 202222222 " ]] || fail "restarts reached the wrong instances"
! bash "$restart" vmi1111111 2>/dev/null || fail "restart-instance.sh accepted a server name"

! grep -q -E 's3cr|p@ss|tok-123' "$work/argv.log" || fail "a credential was on curl's command line"
echo "instance-ids.sh and restart-instance.sh OK."
