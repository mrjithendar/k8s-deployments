#!/usr/bin/env bash
# Copies the cluster's kubeconfig from the k3s control-plane node to this machine, for kubectl.
#
#   contabo-k3s/download-kubeconfig.sh [-i <ssh key>] [-u <ssh user>] [-o <file>] [--merge | --tunnel <port>]
#                                      [<server address>]
#
#   <server address>  public IPv4 of the control-plane node (master-N in the Contabo control panel). Left out, it is
#                     read from the Terraform state: needs the aws CLI, jq and AWS credentials that may read it.
#   -i <ssh key>      private key the servers accept, the one in the workflow's SSH_PRIVATE_KEY secret (default:
#                     what ssh uses anyway: ssh-agent, ~/.ssh/config)
#   -u <ssh user>     default root (ssh_user in terraform/_variables.tf)
#   -o <file>         default ~/.kube/contabo-k3s.yaml
#   --merge           also add it to ~/.kube/config, after a backup of that file; its current context stays
#   --tunnel <port>   reach the API through SSH instead (for machines outside ADMIN_CIDRS, such as a GitHub runner):
#                     an SSH tunnel from 127.0.0.1:<port> to the server's API stays open in the background, and the
#                     copy points at it. Stop it with: pkill -f 'L 127.0.0.1:<port>:'
#
# The copy points at the server's public address, and its cluster, user and context are named contabo-k3s. It holds
# the cluster's admin credentials, so only you can read it. The Kubernetes API answers only the addresses in the
# ADMIN_CIDRS secret. Run this again after the control plane is rebuilt: a new one has new certificates.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
NAME=contabo-k3s

usage() { sed -n '2,20s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }

key="" user=root out="$HOME/.kube/$NAME.yaml" merge=false server="" tunnel=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -i) key="${2:?-i needs a key file}"; shift ;;
    -u) user="${2:?-u needs a user}"; shift ;;
    -o) out="${2:?-o needs a file}"; shift ;;
    --merge) merge=true ;;
    --tunnel) tunnel="${2:?--tunnel needs a local port}"; shift ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) [[ -z "$server" ]] || { echo "One server address only." >&2; exit 2; }; server="$1" ;;
  esac
  shift
done

if [[ -z "$server" ]]; then
  for tool in aws jq; do
    command -v "$tool" >/dev/null || { echo "Give the server's address, or install $tool to read it from the state." >&2; exit 1; }
  done
  # The state's location, from the backend block in terraform/_versions.tf.
  backend() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\\1/p" "$ROOT/terraform/_versions.tf" | head -1; }
  state="s3://$(backend bucket)/$(backend key)"
  server="$(aws s3 cp "$state" - --region "$(backend region)" --only-show-errors \
    | jq -r '[.outputs.nodes.value // {} | to_entries[] | select(.value.role == "server") | .value.ipv4] | first // empty')" \
    || { echo "Could not read $state: give the server's address instead." >&2; exit 1; }
  [[ -n "$server" ]] || { echo "The state names no control-plane node yet: has the workflow's apply run?" >&2; exit 1; }
fi
[[ "$server" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "Not a server address: $server" >&2; exit 2; }

[[ -z "$tunnel" || "$tunnel" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "Not a port: $tunnel" >&2; exit 2; }
[[ -z "$tunnel" ]] || ! $merge || { echo "--tunnel and --merge do not mix: the tunnel's address is this machine's." >&2; exit 2; }

ssh_args=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
[[ -z "$key" ]] || ssh_args+=(-i "$key" -o IdentitiesOnly=yes)

umask 077
mkdir -p "$(dirname -- "$out")"
copy="$(mktemp "$out.XXXXXX")"
merged=""
trap 'rm -f "$copy" ${merged:+"$merged"}' EXIT

# k3s writes it readable by root only.
if ! ssh "${ssh_args[@]}" "$user@$server" \
  'if [ "$(id -u)" = 0 ]; then cat /etc/rancher/k3s/k3s.yaml; else sudo -n cat /etc/rancher/k3s/k3s.yaml; fi' > "$copy"; then
  cat >&2 <<HINT
Could not copy /etc/rancher/k3s/k3s.yaml from $user@$server.
  "Permission denied (publickey)": pass the key of the SSH_PRIVATE_KEY secret with -i.
  "REMOTE HOST IDENTIFICATION HAS CHANGED": the server was reinstalled. Check that, then: ssh-keygen -R $server
  "No such file": k3s is not installed there yet (run the workflow's apply).
HINT
  exit 1
fi
grep -q 'server: https://127.0.0.1:6443' "$copy" || { echo "That is not a k3s kubeconfig." >&2; exit 1; }

api="https://$server:6443"
if [[ -n "$tunnel" ]]; then
  # The API's certificate also names 127.0.0.1.
  api="https://127.0.0.1:$tunnel"
  ssh "${ssh_args[@]}" -f -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
    -L "127.0.0.1:$tunnel:127.0.0.1:6443" "$user@$server" \
    || { echo "Could not open the SSH tunnel on 127.0.0.1:$tunnel." >&2; exit 1; }
  echo "SSH tunnel: 127.0.0.1:$tunnel -> the API. Stop it with: pkill -f 'L 127.0.0.1:$tunnel:'"
fi
sed -e "s#https://127.0.0.1:6443#$api#" -e "s/: default\$/: $NAME/" "$copy" > "$out"
chmod 600 "$out"
echo "Wrote $out (context $NAME)."

if $merge; then
  command -v kubectl >/dev/null || { echo "--merge needs kubectl." >&2; exit 1; }
  config="$HOME/.kube/config"
  if [[ -f "$config" ]]; then
    backup="$config.bak-$(date +%Y%m%d-%H%M%S)"
    cp -p "$config" "$backup"
    current="$(kubectl --kubeconfig "$config" config current-context 2>/dev/null || true)"
    merged="$(mktemp "$config.XXXXXX")"
    # The new file first: its contabo-k3s entries replace older ones of that name.
    KUBECONFIG="$out:$config" kubectl config view --flatten > "$merged"
    [[ -z "$current" ]] || kubectl --kubeconfig "$merged" config use-context "$current" >/dev/null
    mv "$merged" "$config"
    merged=""
    echo "Merged into $config (backup: $backup). Switch with: kubectl config use-context $NAME"
  else
    cp "$out" "$config"
    echo "Copied to $config."
  fi
fi

if command -v kubectl >/dev/null; then
  if kubectl --kubeconfig "$out" get nodes --request-timeout=15s; then
    exit 0
  fi
  cat >&2 <<HINT
The file is written, but the Kubernetes API at $server:6443 did not answer. It only answers the addresses in the
ADMIN_CIDRS secret: add this machine's address (curl -s ifconfig.me), as <address>/32, and run the workflow's apply.
HINT
  exit 1
fi
echo "Use it: KUBECONFIG=$out kubectl get nodes"
