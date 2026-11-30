# shellcheck shell=bash
# Shared by migrate.sh, backup.sh and restore.sh (sourced, not run).
#
# The k3s API server is reached over the internet and cuts large or long `kubectl exec` streams, so nothing big goes
# through one exec: pg_dump / pg_restore run detached inside the database pod, and files move in small chunks, each
# checked, with the whole file verified by SHA-256 at the end.
#
# Environment (all optional):
#   KUBE_CONTEXT   kubectl context (default: the current one)
#   PG_NAMESPACE   namespace of the CloudNativePG cluster (default postgres-db)
#   PG_CLUSTER     cluster name (default postgres-cluster)
#   CHUNK_MB       transfer chunk size in MiB (default 2; lower it on a bad connection)
#   RETRIES        attempts per kubectl call (default 8)

PG_NAMESPACE="${PG_NAMESPACE:-postgres-db}"
PG_CLUSTER="${PG_CLUSTER:-postgres-cluster}"
CHUNK_MB="${CHUNK_MB:-2}"
RETRIES="${RETRIES:-8}"

# The pod that pod/pod_job/download/upload work in. backup.sh and restore.sh use the database primary; migrate.sh
# sets these to a pod of its own while it copies a volume.
CTX="" NS="$PG_NAMESPACE" POD="" CONTAINER=postgres RDIR="" TMP=""

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

K() { kubectl --context "$CTX" -n "$NS" "$@"; }

# A short command in the pod, retried. Only for commands that are safe to run twice.
pod() {
  local i out
  for ((i = 1; i <= RETRIES; i++)); do
    if out="$(K exec "$POD" -c "$CONTAINER" -- "$@" 2>"$TMP/kubectl.err")"; then
      [ -z "$out" ] || printf '%s\n' "$out"
      return 0
    fi
    sleep 2
  done
  cat "$TMP/kubectl.err" >&2
  return 1
}

sql() { pod psql -X -v ON_ERROR_STOP=1 -U postgres -d "${2:-postgres}" -Atc "$1"; }

valid_name() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,62}$ ]]; }

# Finds the primary and makes a private work directory in its pod. Pins the context for the whole run.
init_cluster() {
  command -v kubectl >/dev/null || die "kubectl not found"
  CTX="${KUBE_CONTEXT:-$(kubectl config current-context)}" || die "no current kubectl context"
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgbackup.XXXXXX")"
  POD="$(K get clusters.postgresql.cnpg.io "$PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')" \
    || die "cannot read cluster $PG_NAMESPACE/$PG_CLUSTER (context $CTX)"
  [ -n "$POD" ] || die "cluster $PG_NAMESPACE/$PG_CLUSTER has no current primary"
  RDIR="$(pod mktemp -d /controller/tmp/pgbackup.XXXXXX)" || die "cannot create a work directory in pod $POD"
}

# Stops a job that is still running (Ctrl-C), removes the dumps from the pod and the local scratch files.
cleanup_cluster() {
  if [ -n "$RDIR" ]; then
    # A database name swap (swap-*) is never killed: it takes seconds and must not stop halfway.
    pod sh -c 'for p in "$1"/*.pid; do
                 case "$p" in */swap-*) continue ;; esac
                 [ -f "$p" ] || continue
                 [ -s "${p%.pid}.rc" ] || kill -s TERM -- "-$(cat "$p")" 2>/dev/null
               done
               rm -rf "$1"' sh "$RDIR" >/dev/null 2>&1 \
      || log "warning: could not remove $RDIR in pod $POD (it holds database data: remove it by hand)"
    RDIR=""
  fi
  [ -z "$TMP" ] || rm -rf "$TMP"
}

# pod_job NAME SCRIPT [ARG...]: runs SCRIPT (sh, set -e, ARGs as $1...) detached in the pod and waits for it.
# Starting it twice is harmless, so a dropped connection cannot run it again.
pod_job() {
  local name="$1" script="$2" state
  shift 2
  pod sh -c 'd="$1" n="$2" s="$3"; shift 3
             mkdir "$d/$n.started" 2>/dev/null || exit 0
             setsid nohup sh -c "( set -e; $s ); echo \$? > \"$d/$n.rc\"" sh "$@" >"$d/$n.log" 2>&1 </dev/null &
             echo $! >"$d/$n.pid"' sh "$RDIR" "$name" "$script" "$@" >/dev/null || return 1
  while :; do
    sleep 2
    state="$(pod sh -c 'if [ -s "$1.rc" ]; then cat "$1.rc"
                        elif kill -0 "$(cat "$1.pid")" 2>/dev/null; then echo running
                        elif sleep 1; [ -s "$1.rc" ]; then cat "$1.rc"
                        else echo stopped; fi' sh "$RDIR/$name")" || return 1
    case "$state" in
      running) ;;
      0) return 0 ;;
      *) printf 'job %s failed (%s):\n' "$name" "$state" >&2
         pod tail -n 20 "$RDIR/$name.log" >&2 || true
         return 1 ;;
    esac
  done
}

file_size() { wc -c <"$1" | tr -d ' '; }

sha256_of() {
  if command -v sha256sum >/dev/null; then sha256sum <"$1"; else shasum -a 256 <"$1"; fi | cut -d' ' -f1
}

progress() { [ -t 1 ] && printf '\r        %s: part %s of %s ' "$1" "$2" "$3"; return 0; }
progress_end() { [ -t 1 ] && printf '\r%*s\r' 70 ''; return 0; }

# download POD_PATH LOCAL_PATH
download() {
  local remote="$1" out="$2" size="" sha="" chunk want n i try
  read -r size sha < <(pod sh -c 'echo "$(stat -c %s "$1") $(sha256sum <"$1" | cut -d" " -f1)"' sh "$remote")
  [ -n "$sha" ] || return 1
  chunk=$((CHUNK_MB * 1024 * 1024))
  n=$(((size + chunk - 1) / chunk))
  : >"$out"
  for ((i = 0; i < n; i++)); do
    want=$chunk
    [ "$i" -lt $((n - 1)) ] || want=$((size - i * chunk))
    progress "$(basename "$out")" $((i + 1)) "$n"
    for ((try = 1; ; try++)); do
      K exec "$POD" -c "$CONTAINER" -- dd if="$remote" bs="${CHUNK_MB}M" skip="$i" count=1 status=none \
        >"$TMP/chunk" 2>"$TMP/kubectl.err" || true
      [ "$(file_size "$TMP/chunk")" -eq "$want" ] && break
      [ "$try" -lt "$RETRIES" ] || { progress_end; cat "$TMP/kubectl.err" >&2; return 1; }
      sleep 2
    done
    cat "$TMP/chunk" >>"$out"
  done
  progress_end
  [ "$(sha256_of "$out")" = "$sha" ] || { echo "checksum mismatch after download: $out" >&2; return 1; }
}

# upload LOCAL_PATH POD_PATH
upload() {
  local file="$1" remote="$2" part sum got n i=0 try
  rm -f "$TMP"/part.*
  split -a 4 -b $((CHUNK_MB * 1024 * 1024)) "$file" "$TMP/part." || return 1   # bytes: BSD and GNU split agree
  n="$(find "$TMP" -name 'part.*' | wc -l | tr -d ' ')"
  for part in "$TMP"/part.*; do
    i=$((i + 1))
    sum="$(sha256_of "$part")"
    progress "$(basename "$file")" "$i" "$n"
    for ((try = 1; ; try++)); do
      got="$(K exec -i "$POD" -c "$CONTAINER" -- sh -c 'cat >"$1" && sha256sum <"$1" | cut -d" " -f1' \
               sh "$remote.${part##*/}" <"$part" 2>"$TMP/kubectl.err")" || true
      [ "$got" = "$sum" ] && break
      [ "$try" -lt "$RETRIES" ] || { progress_end; cat "$TMP/kubectl.err" >&2; return 1; }
      sleep 2
    done
  done
  progress_end
  rm -f "$TMP"/part.*
  got="$(pod sh -c 'cat "$1".part.* >"$1" && sha256sum <"$1" | cut -d" " -f1' sh "$remote")" || return 1
  [ "$got" = "$(sha256_of "$file")" ] || { echo "checksum mismatch after upload: $file" >&2; return 1; }
  pod sh -c 'rm -f "$1".part.*' sh "$remote"
}
