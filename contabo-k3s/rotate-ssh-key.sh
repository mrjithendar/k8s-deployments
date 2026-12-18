#!/usr/bin/env bash
# Replaces the cluster's root SSH key (secret SSH_PRIVATE_KEY of environment contabo-k3s) on every node in the
# cluster's Terraform state, after Contabo's notice of 2026-12-17. Workflow rotate-ssh-key.yml runs it, by hand.
#
#   ./rotate-ssh-key.sh check|rotate NODES_JSON     NODES_JSON: `terraform output -json nodes` of contabo-k3s/terraform
#
#   check   A new key goes into the authorized keys beside the current one on every node, must log in, and is taken
#           out again. Then CHECK_SAVE (a command) must show that the key could be saved. Nothing changes.
#   rotate  1. A new key goes in beside the current one on every node, for every user that has the current key (root,
#              and ubuntu where it has it), and must log in as root.
#           2. SAVE_KEY (a command that reads the private key on stdin) saves it as SSH_PRIVATE_KEY.
#           3. Only then is the old key taken out on every node, and it must no longer log in.
#           A failure before 2 takes the new key out again: the old key keeps working and nothing else changed. A
#           failure in 3 leaves the old key beside the new one on that node (a LOOK line names it): the next run
#           takes it out if it is still the one in SSH_PRIVATE_KEY, otherwise remove it by hand.
#
# Only the old key's own lines are removed: any other key in those files stays, and is counted so a person can check
# it. The workflow's logs are public, so nothing printed holds an address or a key, only node names and fingerprints.
# SSH_KEY is the current private key (default ~/.ssh/k3s). Exit 0 when every step passed, 1 otherwise.
set -Eeuo pipefail

(($# == 2)) && [[ $1 == check || $1 == rotate ]] \
  || { sed -n '2,/^set /p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
mode=$1
nodes_json="$(cat "$2")"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/k3s}"
for bin in ssh ssh-keygen jq awk; do command -v "$bin" >/dev/null || { echo "Missing: $bin" >&2; exit 1; }; done
if [[ $mode == rotate ]]; then [[ -n ${SAVE_KEY:-} ]] || { echo "SAVE_KEY is not set" >&2; exit 2; }
else [[ -n ${CHECK_SAVE:-} ]] || { echo "CHECK_SAVE is not set" >&2; exit 2; }
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

old_blob="$(ssh-keygen -y -P '' -f "$SSH_KEY" | awk '{print $2}')" \
  || { echo "SSH_KEY is not a private key without a passphrase" >&2; exit 1; }
fp() { ssh-keygen -lf /dev/stdin <<<"$1" | awk '{print $2}'; }
old_fp="$(fp "$(ssh-keygen -y -P '' -f "$SSH_KEY")")"

ssh-keygen -q -t ed25519 -N '' -C "contabo-k3s $(date -u +%F)" -f "$work/new"
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  while IFS= read -r line; do [[ -z $line ]] || echo "::add-mask::$line"; done <"$work/new"
fi
new_line="$(awk '{print $1, $2, $3, $4}' "$work/new.pub")"
new_blob="$(awk '{print $2}' "$work/new.pub")"
new_fp="$(fp "$new_line")"
echo "current key $old_fp, new key $new_fp"

# Runs on a node as root: add NEW_BLOB OLD_BLOB NEW_LINE | drop BLOB KEEP_BLOB. Touches root's and ubuntu's
# authorized_keys only, rewrites them in place (owner and mode stay), and prints the users it changed.
read -r -d '' node_script <<'NODE' || true
set -euo pipefail
action=$1 blob=$2 keep=$3 line=${4:-}
files=(root:/root/.ssh/authorized_keys)
home="$(getent passwd ubuntu | cut -d: -f6 || true)"
[[ -n $home ]] && files+=("ubuntu:$home/.ssh/authorized_keys")
changed=()
for entry in "${files[@]}"; do
  user=${entry%%:*} f=${entry#*:}
  [[ -f $f ]] || continue
  case $action in
    add)
      grep -qF -- "$keep" "$f" || continue           # only where the current key is
      if ! grep -qF -- "$blob" "$f"; then
        [[ -s $f && -n $(tail -c1 "$f") ]] && echo >>"$f"
        printf '%s\n' "$line" >>"$f"
      fi
      changed+=("$user") ;;
    drop)
      grep -qF -- "$blob" "$f" || continue
      grep -qF -- "$keep" "$f" || { echo "refused: $user would be left without the new key" >&2; exit 1; }
      tmp="$(mktemp)"
      grep -vF -- "$blob" "$f" >"$tmp" || true
      cat "$tmp" >"$f"
      rm -f "$tmp"
      changed+=("$user") ;;
    others)
      n="$(grep -vF -- "$blob" "$f" | grep -cE '^[^#]*(ssh-|ecdsa-|sk-)' || true)"
      echo "$user:$n"
      continue ;;
  esac
done
[[ $action == add ]] && ! printf '%s\n' "${changed[@]}" | grep -qx root && { echo "root does not have the current key" >&2; exit 1; }
((${#changed[@]} == 0)) || printf '%s\n' "${changed[@]}"
NODE

sshx() {   # sshx KEY USER IP COMMAND...
  local key=$1 user=$2 ip=$3; shift 3
  ssh -q -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
    "$user@$ip" "$@"
}
on_node() {   # on_node KEY IP ARGS...: node_script as root
  local key=$1 ip=$2; shift 2
  sshx "$key" root "$ip" "bash -s -- $(printf '%q ' "$@")" <<<"$node_script"
}

mapfile -t nodes < <(jq -r 'to_entries[] | select(.value.ipv4 != null and .value.ipv4 != "") | .key' <<<"$nodes_json")
((${#nodes[@]} > 0)) || { echo "No node with an address in the state" >&2; exit 1; }
ip_of() { jq -r --arg n "$1" '.[$n].ipv4' <<<"$nodes_json"; }
echo "nodes: ${nodes[*]}"

added=()
take_new_out() {   # with the old key: the new key leaves every node it was added to
  local node ok=0
  for node in "${added[@]}"; do
    if on_node "$SSH_KEY" "$(ip_of "$node")" drop "$new_blob" "$old_blob" >/dev/null; then
      echo "$node OK new key taken out again"
    else
      echo "$node LOOK could not take the new key out again ($new_fp): remove it by hand"; ok=1
    fi
  done
  return $ok
}
fail() { echo "FAILED: $*"; take_new_out || true; exit 1; }

# 1. The new key beside the current one, and it logs in as everyone who had the current key.
declare -A users=()
for node in "${nodes[@]}"; do
  out="$(on_node "$SSH_KEY" "$(ip_of "$node")" add "$new_blob" "$old_blob" "$new_line")" \
    || fail "$node: could not add the new key with the current one"
  added+=("$node")
  users[$node]="$(paste -sd' ' <<<"$out")"
  echo "$node OK new key added for ${users[$node]}"
done
for node in "${nodes[@]}"; do
  sshx "$work/new" root "$(ip_of "$node")" true </dev/null || fail "$node: the new key does not log in as root"
  echo "$node OK new key logs in as root"
done

if [[ $mode == check ]]; then
  bash -c "$CHECK_SAVE" </dev/null || fail "the new key could not be saved as SSH_PRIVATE_KEY (CHECK_SAVE failed)"
  echo "OK the new key could be saved as SSH_PRIVATE_KEY"
  take_new_out || exit 1
  for node in "${nodes[@]}"; do
    sshx "$SSH_KEY" root "$(ip_of "$node")" true </dev/null || { echo "$node LOOK the current key no longer logs in"; exit 1; }
  done
  echo "check passed: nothing changed, the current key ($old_fp) still logs in everywhere"
  exit 0
fi

# 2. Saved before anything is taken away.
bash -c "$SAVE_KEY" <"$work/new" || fail "could not save the new key as SSH_PRIVATE_KEY"
echo "OK SSH_PRIVATE_KEY now holds the new key ($new_fp)"

# 3. The old key out everywhere; from here on the new key is the one that works.
status=0
for node in "${nodes[@]}"; do
  ip="$(ip_of "$node")"
  if ! on_node "$work/new" "$ip" drop "$old_blob" "$new_blob" >/dev/null; then
    echo "$node LOOK could not take the old key out ($old_fp): it still logs in there"; status=1; continue
  fi
  if sshx "$SSH_KEY" root "$ip" true </dev/null 2>/dev/null; then
    echo "$node LOOK the old key still logs in as root"; status=1; continue
  fi
  sshx "$work/new" root "$ip" true </dev/null || { echo "$node LOOK the new key no longer logs in"; status=1; continue; }
  others="$(on_node "$work/new" "$ip" others "$new_blob" "$new_blob" | paste -sd' ' -)"
  echo "$node OK old key out, new key logs in; other keys per user: ${others:-none}"
done
((status == 0)) && echo "rotation done: every node accepts only the new key ($new_fp) of the two"
exit $status
