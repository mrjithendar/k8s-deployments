#!/usr/bin/env bash
# Test of discover-nodes.sh and restart-instance.sh against a fake Contabo API (a curl stand-in on PATH): which servers
# become nodes and under which names, over two pages of servers; restarts reach the right servers; and no credential
# reaches curl's command line. Then download-kubeconfig.sh against stand-ins for ssh, aws and kubectl, and the stages
# of reconcile.sh against stand-ins for terraform and ansible. Runs anywhere.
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

# worker-4: the Cloud VPS 6 that was linux-lab joins once its display name is cleared in the panel, and takes the next
# free worker name; while it is still called linux-lab it stays out.
w4() {  # $1: linux-lab's display name; prints the answer
  mkdir -p "$work/w4"
  {
    printf '{"_pagination":{"page":1,"size":100,"totalPages":1},"data":['
    printf '{"name":"vmi0000301","instanceId":301,"displayName":"jithendar-master-1","productId":"V153","region":"EU","status":"running"},'
    for n in 1 2 3; do
      printf '{"name":"vmi000031%s","instanceId":31%s,"displayName":"jithendar-worker-%s","productId":"V166","region":"EU","status":"running"},' "$n" "$n" "$n"
    done
    printf '{"name":"vmi0000320","instanceId":320,"displayName":"%s","productId":"V166","region":"EU","status":"running"}]}' "$1"
  } > "$work/w4/page1.json"
  FAKE_DIR="$work/w4" bash "$here/discover-nodes.sh" <<<"$query" | jq -cS 'map_values(fromjson | .instance_id)'
}
[[ "$(w4 '')" == '{"master-1":"301","worker-1":"311","worker-2":"312","worker-3":"313","worker-4":"320"}' ]] \
  || fail "the cleared linux-lab server is not worker-4: $(w4 '')"
[[ "$(w4 linux-lab)" == '{"master-1":"301","worker-1":"311","worker-2":"312","worker-3":"313"}' ]] \
  || fail "a server still called linux-lab joined: $(w4 linux-lab)"

restart="$here/restart-instance.sh"
bash "$restart" 201111111 202222222 >/dev/null || fail "restart-instance.sh"
[[ "$(tr '\n' ' ' < "$work/restarts.log")" == "201111111 202222222 " ]] || fail "restarts reached the wrong instances"
! bash "$restart" vmi1111111 2>/dev/null || fail "restart-instance.sh accepted a server name"

! grep -q -E 's3cr|p@ss|tok-123' "$work/argv.log" || fail "a credential was on curl's command line"
echo "discover-nodes.sh and restart-instance.sh OK."

# discover-lab-worker.sh: the one server whose display name is exactly linux-lab, over two pages. It reads only, and
# prints no server name and no address.
lab() {  # $1: the servers of page 2 (page 1 stays as above); prints the answer
  mkdir -p "$work/lab"
  cp "$work/page1.json" "$work/lab/page1.json"
  printf '{"_pagination":{"page":2,"size":100,"totalPages":2},"data":[%s]}' "$1" > "$work/lab/page2.json"
  FAKE_DIR="$work/lab" bash "$here/discover-lab-worker.sh" <<<'{"region":"EU","display_name":"linux-lab"}'
}
labsrv() {  # $1 id, $2 region, $3 cancelDate
  printf '{"name":"vmi%s","instanceId":%s,"displayName":"linux-lab","productId":"V170","region":"%s","status":"running","cancelDate":"%s","ipConfig":{"v4":{"ip":"203.0.113.%s"}}}' \
    "$1" "$1" "$2" "$3" "${1: -2}"
}
out="$(lab "$(labsrv 301 EU '')")" || fail "discover-lab-worker.sh failed"
[[ "$out" == '{"matches":"1","instance_id":"301","status":"running","data_center":"","cancelled":"false"}' ]] \
  || fail "lab worker, one match: $out"
! grep -q -E 'vmi|203\.0\.113' <<<"$out" || fail "the lab worker's answer shows a server name or address"
out="$(lab '{"name":"vmi0000310","instanceId":310,"displayName":"linux-lab-old","region":"EU","status":"running"}')"
[[ "$out" == '{"matches":"0","instance_id":"","status":"","data_center":"","cancelled":"false"}' ]] \
  || fail "lab worker, no match: $out"
out="$(lab "$(labsrv 301 EU ''),$(labsrv 302 EU '')")"
[[ "$(jq -r '.matches + "|" + .instance_id' <<<"$out")" == "2|" ]] || fail "lab worker, two matches: $out"
out="$(lab "$(labsrv 301 IND '')")"
[[ "$(jq -r .matches <<<"$out")" == 0 ]] || fail "lab worker in another region: $out"
out="$(lab "$(labsrv 301 EU 2027-01-31)")"
[[ "$(jq -r '.matches + "|" + .cancelled' <<<"$out")" == "1|true" ]] || fail "lab worker, cancelled: $out"
! env -u CNTB_OAUTH2_PASS bash "$here/discover-lab-worker.sh" <<<'{}' 2>/dev/null >/dev/null \
  || fail "discover-lab-worker.sh ran without credentials"
! grep -q -E 's3cr|p@ss|tok-123' "$work/lab/argv.log" || fail "a credential was on curl's command line"
echo "discover-lab-worker.sh OK."

# download-kubeconfig.sh, with stand-ins for ssh (the server's k3s.yaml), aws (the state) and kubectl's "get nodes". The
# merge into ~/.kube/config uses the real kubectl when there is one.
real_kubectl="$(command -v kubectl || true)"
mkdir "$work/kbin" "$work/home"
cat > "$work/kbin/ssh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/ssh.log"
cat <<'YAML'
apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: Q0E=
    server: https://127.0.0.1:6443
  name: default
contexts:
- context:
    cluster: default
    user: default
  name: default
current-context: default
kind: Config
preferences: {}
users:
- name: default
  user:
    client-certificate-data: Q0VSVA==
    client-key-data: S0VZ
YAML
FAKE
cat > "$work/kbin/aws" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/aws.log"
echo '{"outputs":{"nodes":{"value":{"master-2":{"role":"server","ipv4":"192.0.2.10"},"worker-1":{"role":"agent","ipv4":"192.0.2.11"}}}}}'
FAKE
cat > "$work/kbin/kubectl" <<'FAKE'
#!/usr/bin/env bash
case " $* " in *" get nodes "*) echo "kubectl $*" >> "$FAKE_DIR/kubectl.log"; exit 0 ;; esac
[[ -n "$REAL_KUBECTL" ]] || exit 3
exec "$REAL_KUBECTL" "$@"
FAKE
chmod +x "$work/kbin/"*
kubeconfig() { HOME="$work/home" REAL_KUBECTL="$real_kubectl" PATH="$work/kbin:$PATH" bash "$here/download-kubeconfig.sh" "$@"; }
copy="$work/home/.kube/contabo-k3s.yaml"

# The address from the state: the control-plane node's, with the backend of terraform/_versions.tf.
kubeconfig -i "$work/key" >/dev/null || fail "download-kubeconfig.sh from the state"
grep -q 's3 cp s3://jithendardharmapuri/terraform/contabo-k3s.tfstate - --region us-east-1' "$work/aws.log" \
  || fail "read the wrong state: $(cat "$work/aws.log")"
grep -q -- "-i $work/key -o IdentitiesOnly=yes root@192.0.2.10 " "$work/ssh.log" || fail "ssh: $(cat "$work/ssh.log")"
grep -q 'server: https://192.0.2.10:6443' "$copy" || fail "not pointed at the server"
! grep -q -E ': default$|127\.0\.0\.1' "$copy" || fail "default names or 127.0.0.1 left"
[[ "$(grep -c ': contabo-k3s$' "$copy")" == 6 ]] || fail "cluster, user and context not all named contabo-k3s"
[[ "$(stat -c %a "$copy" 2>/dev/null || stat -f %Lp "$copy")" == 600 ]] || fail "the copy is readable by others"
grep -q -- "--kubeconfig $copy get nodes" "$work/kubectl.log" || fail "no check against the API"

# Through an SSH tunnel: a second ssh holds the tunnel, and the copy points at it. Not with --merge.
: > "$work/ssh.log"
kubeconfig -i "$work/key" --tunnel 16443 -o "$work/tunnel.yaml" 198.51.100.7 >/dev/null || fail "--tunnel"
grep -q 'server: https://127.0.0.1:16443' "$work/tunnel.yaml" || fail "--tunnel: not pointed at the tunnel"
grep -q -- "-f -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -L 127.0.0.1:16443:127.0.0.1:6443 root@198.51.100.7" \
  "$work/ssh.log" || fail "--tunnel: no tunnel: $(cat "$work/ssh.log")"
! kubeconfig --tunnel 16443 --merge 198.51.100.7 >/dev/null 2>&1 || fail "--tunnel with --merge was accepted"
! kubeconfig --tunnel 0 198.51.100.7 >/dev/null 2>&1 || fail "--tunnel 0 was accepted"

# An address given; a bad one refused.
kubeconfig -u admin 198.51.100.7 >/dev/null || fail "download-kubeconfig.sh with an address"
grep -q 'admin@198.51.100.7 ' "$work/ssh.log" || fail "ssh with -u: $(tail -1 "$work/ssh.log")"
! kubeconfig 'x;rm -rf /' >/dev/null 2>&1 || fail "accepted a bad address"

if [[ -n "$real_kubectl" ]]; then
  # --merge: replaces an older contabo-k3s entry, keeps the other clusters and the current context, backs up.
  cat > "$work/home/.kube/config" <<'YAML'
apiVersion: v1
kind: Config
clusters:
- cluster: {server: "https://203.0.113.1:6443"}
  name: contabo-k3s
- cluster: {server: "https://203.0.113.9:6443"}
  name: mk4
contexts:
- context: {cluster: contabo-k3s, user: contabo-k3s}
  name: contabo-k3s
- context: {cluster: mk4, user: mk4}
  name: mk4
current-context: mk4
users:
- name: contabo-k3s
  user: {token: old}
- name: mk4
  user: {token: mk4-token}
YAML
  kubeconfig --merge 192.0.2.10 >/dev/null || fail "download-kubeconfig.sh --merge"
  cfg="$work/home/.kube/config"
  [[ "$("$real_kubectl" --kubeconfig "$cfg" config current-context)" == mk4 ]] || fail "--merge changed the current context"
  [[ "$("$real_kubectl" --kubeconfig "$cfg" config view -o jsonpath='{.clusters[?(@.name=="contabo-k3s")].cluster.server}')" \
    == https://192.0.2.10:6443 ]] || fail "--merge kept the old contabo-k3s server"
  [[ "$("$real_kubectl" --kubeconfig "$cfg" config view --raw -o jsonpath='{.users[?(@.name=="contabo-k3s")].user.client-key-data}')" \
    == S0VZ ]] || fail "--merge lost or redacted the client key"
  [[ "$("$real_kubectl" --kubeconfig "$cfg" config view --raw -o jsonpath='{.users[?(@.name=="mk4")].user.token}')" \
    == mk4-token ]] || fail "--merge lost another cluster's user"
  ls "$work/home/.kube/config.bak-"* >/dev/null 2>&1 || fail "--merge made no backup"
  echo "download-kubeconfig.sh OK (with --merge)."
else
  echo "download-kubeconfig.sh OK (--merge not tested: no kubectl)."
fi

# reconcile.sh's stages: which playbooks each one runs, with which limits. terraform and ansible are stand-ins; the plan
# has master-1 and two workers.
mkdir "$work/rbin"
cat > "$work/rbin/terraform" <<'FAKE'
#!/usr/bin/env bash
args=("$@"); [[ "${args[0]}" == -chdir=* ]] && args=("${args[@]:1}")
echo "terraform ${args[*]}" >> "$FAKE_DIR/steps.log"
case "${args[0]}" in
  plan) for a in "${args[@]}"; do [[ "$a" == -out=* ]] && : > "${a#-out=}"; done ;;
  show) echo '{"planned_values":{"outputs":{"k3s_nodes":{"value":["master-1","worker-1","worker-2"]},"k3s_workers":{"value":["worker-1","worker-2"]}}},"prior_state":{"values":{"root_module":{"resources":[]}}}}' ;;
esac
FAKE
cat > "$work/rbin/ansible-galaxy" <<'FAKE'
#!/usr/bin/env bash
FAKE
cat > "$work/rbin/ansible-playbook" <<'FAKE'
#!/usr/bin/env bash
echo "ansible-playbook $*" >> "$FAKE_DIR/steps.log"
FAKE
cat > "$work/rbin/ansible" <<'FAKE'
#!/usr/bin/env bash
printf '  hosts (2):\n    worker-1\n    worker-2\n'
FAKE
chmod +x "$work/rbin/"*
reconcile() {
  : > "$work/steps.log"
  K3S_TOKEN=t TF_VAR_ssh_public_key='ssh-ed25519 AAAA' PATH="$work/rbin:$PATH" bash "$here/reconcile.sh" "$@" > "$work/out.log" 2>&1
}
playbooks() { sed -n 's/^ansible-playbook -i terraform_provider.yml //p' "$work/steps.log" | tr '\n' '|'; }

reconcile --yes --control-plane-only || fail "--control-plane-only: $(cat "$work/out.log")"
want='drain-removed.yml -e {"desired_nodes": ["master-1","worker-1","worker-2"], "current_addresses": {}}|private-network.yml|prepare.yml|admission-guard.yml|flannel-backend.yml --limit server|k3s.orchestration.site --limit server|server-ready.yml|k3s-rejoin.yml|load-balancer.yml|'
[[ "$(playbooks)" == "$want" ]] || fail "--control-plane-only ran: $(playbooks)"
grep -q '^terraform apply -input=false /' "$work/steps.log" || fail "--control-plane-only did not apply the plan"

reconcile --yes || fail "all stages: $(cat "$work/out.log")"
[[ "$(playbooks)" == "${want}flannel-backend.yml --limit agent|k3s.orchestration.site --limit agent|verify.yml -e {\"desired_nodes\": [\"master-1\",\"worker-1\",\"worker-2\"]}|" ]] \
  || fail "all stages ran: $(playbooks)"

reconcile --workers worker-2 || fail "--workers: $(cat "$work/out.log")"
[[ "$(playbooks)" == 'flannel-backend.yml --limit worker-2:&agent|k3s.orchestration.site --limit worker-2:&agent|' ]] \
  || fail "--workers ran: $(playbooks)"
! grep -q -E '^terraform (plan|apply)' "$work/steps.log" || fail "--workers planned or applied"
reconcile --workers worker-1,worker-2 \
  && [[ "$(playbooks)" == 'flannel-backend.yml --limit worker-1:worker-2:&agent|k3s.orchestration.site --limit worker-1:worker-2:&agent|' ]] \
  || fail "--workers with two: $(playbooks)"

reconcile --edge || fail "--edge: $(cat "$work/out.log")"
[[ "$(playbooks)" == 'edge.yml|' ]] || fail "--edge ran: $(playbooks)"
! grep -q -E '^terraform (plan|apply)' "$work/steps.log" || fail "--edge planned or applied"

reconcile --check master-1,worker-1 || fail "--check: $(cat "$work/out.log")"
[[ "$(playbooks)" == 'verify.yml -e {"desired_nodes": ["master-1","worker-1"]}|' ]] || fail "--check ran: $(playbooks)"

! reconcile --workers 'worker-1;rm -rf /' || fail "--workers accepted a bad name"
! grep -q terraform "$work/steps.log" || fail "a bad name got as far as terraform"
: > "$work/steps.log"
! env -u K3S_TOKEN PATH="$work/rbin:$PATH" bash "$here/reconcile.sh" --workers worker-1 >/dev/null 2>&1 \
  || fail "--workers ran without K3S_TOKEN"
[[ ! -s "$work/steps.log" ]] || fail "--workers without K3S_TOKEN got as far as terraform"
echo "reconcile.sh stages OK."

