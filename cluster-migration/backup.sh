#!/usr/bin/env bash
# Back up the databases of the PostgreSQL (CloudNativePG) cluster into BACKUP_ROOT.
#
#   ./backup.sh                 all databases
#   ./backup.sh moks jithendar  only these
#
# Each run creates <BACKUP_ROOT>/<YYYY-MM-DD_HHMMSS>/ with
#   <database>.dump   pg_dump custom format (compressed)
#   globals.sql       roles and their password hashes
#   databases.tsv     name, owner, encoding, collation, ctype (restore.sh needs it)
#   SHA256SUMS        checksums of the files above
#   info.txt          where and when it was taken
# A run that fails keeps the name <time>.partial, which restore.sh ignores. Old backups are never deleted.
# The files contain all your data: they are readable by you only.
#
# Environment: BACKUP_ROOT (default: backups/ next to this script, which Git ignores), plus the variables listed in
# lib.sh. KUBE_CONTEXT picks the cluster (default: the current context).

# Started as "sh backup.sh": sh is a POSIX shell (or bash in POSIX mode), which cannot run this. Start again in bash.
if [ -z "${BASH_VERSION:-}" ] || case ":${SHELLOPTS:-}:" in *:posix:*) true ;; *) false ;; esac; then
  [ -z "${PGBACKUP_REEXEC:-}" ] || { echo "ERROR: needs bash, not in POSIX mode" >&2; exit 1; }
  export PGBACKUP_REEXEC=1
  exec bash "$0" "$@"
fi
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
BACKUP_ROOT="${BACKUP_ROOT:-$HERE/backups}"

case "${1:-}" in
  -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
  -*) die "unknown option $1 (--help)" ;;
esac

trap cleanup_cluster EXIT
trap 'exit 130' INT TERM
init_cluster
log "context $CTX, cluster $PG_NAMESPACE/$PG_CLUSTER, primary $POD"

all="$(sql 'select datname from pg_database where not datistemplate and datallowconn order by 1')" \
  || die "cannot list the databases"
if [ $# -gt 0 ]; then
  for db in "$@"; do grep -qxF -- "$db" <<<"$all" || die "no database '$db' (there are: $(echo $all))"; done
  dbs="$*"
else
  dbs="$all"
fi
for db in $dbs; do valid_name "$db" || die "unsupported database name: $db"; done

STAMP="$(date +%Y-%m-%d_%H%M%S)"
DEST="$BACKUP_ROOT/$STAMP"
WORK="$DEST.partial"
mkdir -p "$BACKUP_ROOT"
mkdir "$WORK"

{
  echo "taken:   $(date '+%Y-%m-%d %H:%M:%S %z')"
  echo "context: $CTX"
  echo "cluster: $PG_NAMESPACE/$PG_CLUSTER (pod $POD)"
  echo "server:  PostgreSQL $(sql 'show server_version')"
} >"$WORK/info.txt"

sql "select datname, pg_get_userbyid(datdba), pg_encoding_to_char(encoding), datcollate, datctype
     from pg_database where not datistemplate and datallowconn order by 1" | tr '|' '\t' |
  while IFS="$(printf '\t')" read -r name rest; do
    for db in $dbs; do [ "$db" != "$name" ] || printf '%s\t%s\n' "$name" "$rest"; done
  done >"$WORK/databases.tsv"

failed=""

log "roles (globals.sql)"
pod_job globals 'pg_dumpall -U postgres --globals-only -f "$1"' "$RDIR/globals.sql" \
  && download "$RDIR/globals.sql" "$WORK/globals.sql" \
  || failed="$failed globals"

for db in $dbs; do
  log "$db"
  start=$(date +%s)
  # pg_restore -f /dev/null reads the whole archive, so an unreadable dump is caught here. One dump in the pod at a time.
  if pod_job "dump-$db" 'pg_dump -U postgres -Fc -f "$1" -d "$2"; pg_restore -f /dev/null "$1"' "$RDIR/$db.dump" "$db" \
     && download "$RDIR/$db.dump" "$WORK/$db.dump"; then
    log "  ok   $(du -h "$WORK/$db.dump" | cut -f1 | tr -d ' ') in $(($(date +%s) - start))s"
  else
    log "  FAIL $db"
    rm -f "$WORK/$db.dump"
    failed="$failed $db"
  fi
  pod rm -f "$RDIR/$db.dump" >/dev/null || true
done

for f in "$WORK"/*.dump "$WORK/globals.sql"; do
  [ -f "$f" ] || continue
  printf '%s  %s\n' "$(sha256_of "$f")" "$(basename "$f")"
done >"$WORK/SHA256SUMS"

[ -z "$failed" ] || die "failed:$failed (what did work is in $WORK)"

mv "$WORK" "$DEST"
log "backup complete: $DEST ($(du -sh "$DEST" | cut -f1 | tr -d ' '))"
