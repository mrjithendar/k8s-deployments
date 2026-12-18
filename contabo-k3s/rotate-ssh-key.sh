#!/usr/bin/env bash
# Replaces the cluster's root SSH key (secret SSH_PRIVATE_KEY of environment contabo-k3s) on every node in the
# cluster's Terraform state, after Contabo's notice of 2026-12-17. Workflow rotate-ssh-key.yml runs it, by hand.
#
#   ./rotate-ssh-key.sh check|rotate NODES_JSON     NODES_JSON: `terraform output -json nodes` of contabo-k3s/terraform
#
#   check   A new key goes into the authorized keys beside the current one on every node, must log in, and is taken
#           out again. Then CHECK_SAVE (a command) must show that the key could be saved. Nothing changes. It refuses
#           while a rotation is pending (see below).
#   rotate  With no rotation pending:
#           1. A new key goes in beside the current one on every node, for every user that has the current key (root,
#              and ubuntu where it has it), and must log in as root.
#           2. The rotation state is written (STATE_SET): both public keys and every node as "pending".
#           3. SAVE_KEY (a command that reads the private key on stdin) saves it as SSH_PRIVATE_KEY.
#           4. Only then is the original key taken out, node by node. A node is "revoked" once its files no longer
#              hold the original key, the original key no longer logs in and the new one does; the state is written
#              after every node. When every node is revoked the state is cleared (STATE_CLEAR).
#           A failure before 2 takes the new key out again: nothing changed. A failure in 2 does the same. A failure
#           in 3 leaves both keys working and the state in place, since the save may still have gone through.
#
#           With a rotation pending (STATE_GET returns its state), rotate resumes it and starts nothing new:
#           - SSH_PRIVATE_KEY is the rotation's new key: the original key is taken out of every node not yet
#             "revoked", each is checked as above (by the files and the new key, since the original private key is
#             gone), and the state is cleared once every node is revoked. Nodes that still fail stay "pending".
#           - SSH_PRIVATE_KEY is still the original key (the save never happened): the new key is taken out of every
#             node again and the state is cleared. Run rotate again for a new rotation.
#           - Anything else: nothing is touched; a person compares the state with the secret.
#           A node in the state that is no longer in the cluster's state is "gone" and holds nothing up.
#
# The state holds public keys, node names and statuses only, never a private key. Only the original key's own lines
# are removed: any other key in those files stays, and is counted so a person can check it. The workflow's logs are
# public, so nothing printed holds an address or a key, only node names and fingerprints.
# SSH_KEY is the current private key (default ~/.ssh/k3s). STATE_GET prints the state (nothing when none is
# pending; it fails only when it cannot tell), STATE_SET reads it on stdin, STATE_CLEAR removes it. Without them,
# STATE_FILE (a local file) holds the state. Exit 0 when every step passed, 1 otherwise, 2 on usage errors.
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
# shellcheck disable=SC2016  # the commands run later, with STATE_FILE exported
if [[ -z ${STATE_GET:-} ]]; then
  [[ -n ${STATE_FILE:-} ]] || { echo "Set STATE_GET, STATE_SET and STATE_CLEAR, or STATE_FILE" >&2; exit 2; }
  STATE_GET='cat "$STATE_FILE" 2>/dev/null || true'
  STATE_SET='cat >"$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"'
  STATE_CLEAR='rm -f "$STATE_FILE"'
  export STATE_FILE
fi
[[ -n ${STATE_SET:-} && -n ${STATE_CLEAR:-} ]] || { echo "STATE_SET and STATE_CLEAR must be set with STATE_GET" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A copy of the current key, so that a save to the same file cannot change which key is "current" mid-run.
(umask 077; cp "$SSH_KEY" "$work/current") || { echo "SSH_KEY cannot be read" >&2; exit 1; }
SSH_KEY="$work/current"
pub_of() { ssh-keygen -y -P '' -f "$1" | awk '{print $1, $2}'; }
fp() { ssh-keygen -lf /dev/stdin <<<"$1" | awk '{print $2}'; }
cur_pub="$(pub_of "$SSH_KEY")" || { echo "SSH_KEY is not a private key without a passphrase" >&2; exit 1; }
cur_blob="${cur_pub#* }"
cur_fp="$(fp "$cur_pub")"

# Runs on a node as root: add NEW_BLOB OLD_BLOB NEW_LINE | drop BLOB KEEP_BLOB | others BLOB | has BLOB. Touches
# root's and ubuntu's authorized_keys only, rewrites them in place (owner and mode stay), and prints the users it
# changed (has: the users whose file holds BLOB). NODE_ROOT and UBUNTU_HOME exist for the tests only: sshd passes no
# environment, so on a node both are unset.
read -r -d '' node_script <<'NODE' || true
set -euo pipefail
action=$1 blob=$2 keep=${3:-} line=${4:-}
files=("root:${NODE_ROOT:-}/root/.ssh/authorized_keys")
home="${UBUNTU_HOME:-$(getent passwd ubuntu | cut -d: -f6 || true)}"
[[ -n $home ]] && files+=("ubuntu:${NODE_ROOT:-}$home/.ssh/authorized_keys")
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
      grep -qF -- "$keep" "$f" || { echo "refused: $user would be left without the key that stays" >&2; exit 1; }
      tmp="$(mktemp)"
      grep -vF -- "$blob" "$f" >"$tmp" || true
      cat "$tmp" >"$f"
      rm -f "$tmp"
      changed+=("$user") ;;
    has)
      grep -qF -- "$blob" "$f" && changed+=("$user")
      continue ;;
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
ip_of() { jq -r --arg n "$1" '.[$n].ipv4 // empty' <<<"$nodes_json"; }
echo "nodes: ${nodes[*]}"

# The rotation state: {"v":1,"started":..,"original":"TYPE BLOB","replacement":"TYPE BLOB","nodes":{NAME:STATUS}}.
state_get() { bash -c "$STATE_GET" </dev/null; }
state_put() { jq -c . <<<"$1" | bash -c "$STATE_SET" >/dev/null; }
state_clear() { bash -c "$STATE_CLEAR" </dev/null >/dev/null; }
state="$(state_get)" || { echo "FAILED: could not read the rotation state, so nothing was touched"; exit 1; }
if [[ -n $state ]]; then
  jq -e '.v == 1 and (.original | type == "string") and (.replacement | type == "string") and (.nodes | type == "object")' \
    <<<"$state" >/dev/null 2>&1 || { echo "FAILED: the rotation state cannot be read as one; nothing was touched"; exit 1; }
fi

summary() {   # one line per node of the state
  jq -r '.nodes | to_entries[] | "\(.key) \(.value)"' <<<"$1"
}

# Revokes the original key on one node with the key that stays. Prints the node's line; fails if it is not revoked.
revoke_node() {   # revoke_node NODE KEEP_KEY_FILE ORIGINAL_BLOB KEEP_BLOB [ORIGINAL_KEY_FILE]
  local node=$1 keep_key=$2 orig_blob=$3 keep_blob=$4 orig_key=${5:-} ip held others
  ip="$(ip_of "$node")"
  on_node "$keep_key" "$ip" drop "$orig_blob" "$keep_blob" >/dev/null \
    || { echo "$node LOOK could not take the original key out: it may still log in there"; return 1; }
  held="$(on_node "$keep_key" "$ip" has "$orig_blob" | paste -sd' ' -)" \
    || { echo "$node LOOK could not read the authorized keys after taking the original key out"; return 1; }
  [[ -z $held ]] || { echo "$node LOOK the original key is still authorized for: $held"; return 1; }
  if [[ -n $orig_key ]] && sshx "$orig_key" root "$ip" true </dev/null 2>/dev/null; then
    echo "$node LOOK the original key still logs in as root"; return 1
  fi
  sshx "$keep_key" root "$ip" true </dev/null || { echo "$node LOOK the new key no longer logs in"; return 1; }
  others="$(on_node "$keep_key" "$ip" others "$keep_blob" | paste -sd' ' -)"
  echo "$node OK original key out, new key logs in; other keys per user: ${others:-none}"
}

# Takes the original key out of every node still pending, writing the state after each one, and clears it at the end.
revoke_all() {   # revoke_all KEEP_KEY_FILE [ORIGINAL_KEY_FILE]
  local keep_key=$1 orig_key=${2:-} orig_blob keep_blob node status=0
  orig_blob="$(jq -r '.original | split(" ")[1]' <<<"$state")"
  keep_blob="$(jq -r '.replacement | split(" ")[1]' <<<"$state")"
  while IFS= read -r node; do
    if [[ -z $(ip_of "$node") ]]; then
      echo "$node LOOK no longer in the cluster's state: marked gone"
      state="$(jq --arg n "$node" '.nodes[$n] = "gone"' <<<"$state")"
    elif revoke_node "$node" "$keep_key" "$orig_blob" "$keep_blob" "$orig_key"; then
      state="$(jq --arg n "$node" '.nodes[$n] = "revoked"' <<<"$state")"
    else
      status=1; continue
    fi
    state_put "$state" || { echo "$node LOOK revoked, but the rotation state could not be written; a resume checks it again"; status=1; }
  done < <(jq -r '.nodes | to_entries[] | select(.value == "pending") | .key' <<<"$state")
  for node in "${nodes[@]}"; do
    jq -e --arg n "$node" '.nodes | has($n)' <<<"$state" >/dev/null \
      || echo "$node not part of this rotation (joined later, with the new key)"
  done
  if ((status == 0)) && jq -e '[.nodes[] | select(. == "pending")] | length == 0' <<<"$state" >/dev/null; then
    state_clear || { echo "LOOK every node is revoked, but the rotation state could not be cleared"; return 1; }
    echo "rotation done: every node is verified without the original key ($(fp "$(jq -r .original <<<"$state")"))"
    return 0
  fi
  echo "rotation still pending; run rotate again to resume it:"
  summary "$state"
  return 1
}

# A pending rotation is finished, or undone, before anything new starts.
if [[ -n $state ]]; then
  orig_fp="$(fp "$(jq -r .original <<<"$state")")"
  repl_fp="$(fp "$(jq -r .replacement <<<"$state")")"
  echo "pending rotation from $(jq -r '.started // "?"' <<<"$state"): original $orig_fp, new $repl_fp"
  summary "$state"
  if [[ $mode == check ]]; then
    echo "FAILED: a rotation is pending; run rotate to finish it before a check"
    exit 1
  fi
  if [[ $cur_fp == "$repl_fp" ]]; then
    echo "SSH_PRIVATE_KEY holds the new key: resuming the revocation"
    revoke_all "$SSH_KEY" && exit 0 || exit 1
  elif [[ $cur_fp == "$orig_fp" ]]; then
    echo "SSH_PRIVATE_KEY still holds the original key: the new key was never saved, so it is taken out again"
    repl_blob="$(jq -r '.replacement | split(" ")[1]' <<<"$state")"
    status=0
    for node in "${nodes[@]}"; do
      ip="$(ip_of "$node")"
      if on_node "$SSH_KEY" "$ip" drop "$repl_blob" "$cur_blob" >/dev/null \
        && held="$(on_node "$SSH_KEY" "$ip" has "$repl_blob")" && [[ -z $held ]] \
        && sshx "$SSH_KEY" root "$ip" true </dev/null; then
        echo "$node OK new key taken out, original key logs in"
      else
        echo "$node LOOK could not take the new key out ($repl_fp)"; status=1
      fi
    done
    ((status == 0)) || { echo "rotation still pending; run rotate again"; exit 1; }
    state_clear || { echo "LOOK the new key is out everywhere, but the rotation state could not be cleared"; exit 1; }
    echo "the interrupted rotation is undone: the original key ($orig_fp) is the only one of the two; run rotate again"
    exit 0
  else
    echo "FAILED: SSH_PRIVATE_KEY ($cur_fp) is neither key of the pending rotation; nothing was touched"
    exit 1
  fi
fi

# No rotation pending: a new one.
ssh-keygen -q -t ed25519 -N '' -C "contabo-k3s $(date -u +%F)" -f "$work/new"
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  while IFS= read -r line; do [[ -z $line ]] || echo "::add-mask::$line"; done <"$work/new"
fi
new_line="$(awk '{print $1, $2, $3, $4}' "$work/new.pub")"
new_pub="$(awk '{print $1, $2}' "$work/new.pub")"
new_blob="${new_pub#* }"
new_fp="$(fp "$new_pub")"
echo "current key $cur_fp, new key $new_fp"

added=()
take_new_out() {   # with the current key: the new key leaves every node it was added to
  local node ok=0
  for node in "${added[@]}"; do
    if on_node "$SSH_KEY" "$(ip_of "$node")" drop "$new_blob" "$cur_blob" >/dev/null; then
      echo "$node OK new key taken out again"
    else
      echo "$node LOOK could not take the new key out again ($new_fp): remove it by hand"; ok=1
    fi
  done
  return $ok
}
fail() { echo "FAILED: $*"; take_new_out || true; exit 1; }

# 1. The new key beside the current one, and it logs in as everyone who had the current key.
for node in "${nodes[@]}"; do
  out="$(on_node "$SSH_KEY" "$(ip_of "$node")" add "$new_blob" "$cur_blob" "$new_line")" \
    || fail "$node: could not add the new key with the current one"
  added+=("$node")
  echo "$node OK new key added for $(paste -sd' ' <<<"$out")"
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
  echo "check passed: nothing changed, the current key ($cur_fp) still logs in everywhere"
  exit 0
fi

# 2. The state first, so that a run that stops after the save can be resumed.
state="$(jq -n --arg started "$(date -u +%FT%TZ)" --arg o "$cur_pub" --arg r "$new_pub" \
  '{v: 1, started: $started, original: $o, replacement: $r, nodes: ($ARGS.positional | map({(.): "pending"}) | add)}' \
  --args "${nodes[@]}")"
state_put "$state" || { state_clear || true; fail "could not write the rotation state"; }
echo "OK rotation state written: ${#nodes[@]} nodes pending"

# 3. Saved before anything is taken away. If the save may have gone through, both keys stay and the state stays.
if ! bash -c "$SAVE_KEY" <"$work/new"; then
  echo "FAILED: could not confirm that SSH_PRIVATE_KEY holds the new key ($new_fp)."
  echo "Both keys still log in everywhere. Run rotate again: it finishes this rotation if the secret holds the new"
  echo "key, and takes the new key out again if it still holds the original one."
  exit 1
fi
echo "OK SSH_PRIVATE_KEY now holds the new key ($new_fp)"

# 4. The original key out, node by node; the state follows each node.
revoke_all "$work/new" "$SSH_KEY" && exit 0 || exit 1
