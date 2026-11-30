#!/usr/bin/env bash
# Restore databases from a backup.sh folder into the PostgreSQL (CloudNativePG) cluster.
#
#   ./restore.sh --list                               the backups there are
#   ./restore.sh latest moks --into moks_check        restore under another name; touches nothing existing
#   ./restore.sh latest moks                          only if "moks" is missing or empty
#   ./restore.sh 2026-11-29_120000 moks --replace     replace a database that has data
#   ./restore.sh latest --all [--replace]             every database in the backup (except "postgres")
#
# Options:
#   --into NAME   restore one database as NAME
#   --replace     allow a target that has data. The backup is restored into a new database first; only when that
#                 worked are the names swapped. The old data stays as <name>_before_<time> (connections disabled)
#                 until you drop it.
#   --yes         do not ask for confirmation
#
# With --replace, stop the applications that write to the database first: rows written after the backup was taken are
# not in the restored database (they stay in the _before_ one), and open connections are cut at the swap.
#
# Roles are not restored: they must exist (Terraform var.postgres_databases creates them; for an empty cluster without
# it, review <backup>/globals.sql and apply it by hand). Database-level GRANTs and ALTER DATABASE settings are not
# part of the backup.
#
# Environment: BACKUP_ROOT (default: backups/ next to this script, which Git ignores), plus the variables listed in
# lib.sh. KUBE_CONTEXT picks the cluster (default: the current context).

# Started as "sh restore.sh": sh is a POSIX shell (or bash in POSIX mode), which cannot run this. Start again in bash.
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
TAB="$(printf '\t')"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

list_backups() {
  find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??_??????' | sort
}

BACKUP="" DBS="" INTO="" ALL=0 REPLACE=0 YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --list)
      list_backups | while read -r d; do
        printf '%s  %6s  %s\n' "$(basename "$d")" "$(du -sh "$d" | cut -f1 | tr -d ' ')" \
          "$(cut -f1 "$d/databases.tsv" | tr '\n' ' ')"
      done
      exit 0 ;;
    --into) [ $# -ge 2 ] || die "--into needs a name"; INTO="$2"; shift ;;
    --all) ALL=1 ;;
    --replace) REPLACE=1 ;;
    --yes|-y) YES=1 ;;
    -*) die "unknown option $1 (--help)" ;;
    *) if [ -z "$BACKUP" ]; then BACKUP="$1"; else DBS="$DBS $1"; fi ;;
  esac
  shift
done
[ -n "$BACKUP" ] || { usage; exit 2; }

if [ "$BACKUP" = latest ]; then
  DIR="$(list_backups | tail -n 1)"
  [ -n "$DIR" ] || die "no backup in $BACKUP_ROOT"
elif [ -d "$BACKUP_ROOT/$BACKUP" ]; then DIR="$BACKUP_ROOT/$BACKUP"
else DIR="$BACKUP"
fi
[ -f "$DIR/databases.tsv" ] && [ -f "$DIR/SHA256SUMS" ] || die "not a backup folder: $DIR"
case "$DIR" in *.partial) die "$DIR is from a backup that did not finish" ;; esac

if [ "$ALL" = 1 ]; then
  [ -z "$DBS" ] || die "give --all or database names, not both"
  DBS="$(cut -f1 "$DIR/databases.tsv" | grep -vx postgres || true)"
fi
DBS="$(echo $DBS)"
[ -n "$DBS" ] || die "which database? give names or --all (in this backup: $(echo $(cut -f1 "$DIR/databases.tsv")))"
if [ -n "$INTO" ]; then
  [ "$ALL" = 0 ] && [ "$(wc -w <<<"$DBS" | tr -d ' ')" = 1 ] || die "--into takes exactly one database"
fi

# The local files first: nothing is touched if one is missing or damaged.
for db in $DBS; do
  valid_name "$db" || die "unsupported database name: $db"
  [ -f "$DIR/$db.dump" ] || die "$db is not in $DIR"
  want="$(awk -v f="$db.dump" '$2 == f {print $1}' "$DIR/SHA256SUMS")"
  [ "$(sha256_of "$DIR/$db.dump")" = "$want" ] || die "$DIR/$db.dump does not match its checksum"
  target="${INTO:-$db}"
  valid_name "$target" || die "unsupported database name: $target"
  case "$target" in postgres|template0|template1) die "will not restore into the system database '$target'" ;; esac
done

SCRATCH=""
cleanup() {
  # A half restored copy this run made. Never an existing database.
  if [ -n "$SCRATCH" ]; then
    sql "drop database if exists \"$SCRATCH\" with (force)" >/dev/null 2>&1 \
      || log "warning: left over database $SCRATCH (drop it by hand)"
  fi
  cleanup_cluster
}
trap cleanup EXIT
trap 'exit 130' INT TERM
init_cluster

# missing | empty | data
state_of() {
  local found objects
  found="$(sql "select count(*) from pg_database where datname = '$1'")" || return 1
  [ "$found" = 1 ] || { echo missing; return 0; }
  objects="$(sql "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname not in ('pg_catalog', 'information_schema') and n.nspname !~ '^pg_(toast|temp)'
      and c.relkind in ('r','p','v','m','S','f')
      and not exists (select 1 from pg_depend d
                      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')" "$1")" || return 1
  if [ "$objects" = 0 ]; then echo empty; else echo data; fi
}

row_of() { awk -F'\t' -v d="$1" '$1 == d' "$DIR/databases.tsv"; }

echo "Backup:  $DIR"
sed 's/^/         /' "$DIR/info.txt"
echo "Target:  context $CTX, cluster $PG_NAMESPACE/$PG_CLUSTER, primary $POD"
echo

blocked=""
for db in $DBS; do
  target="${INTO:-$db}"
  IFS="$TAB" read -r _ owner _ <<<"$(row_of "$db")"
  valid_name "$owner" || die "no usable owner for $db in databases.tsv"
  [ "$(sql "select count(*) from pg_roles where rolname = '$owner'")" = 1 ] \
    || die "role '$owner' (owner of $db) does not exist in this cluster: create it first"
  state="$(state_of "$target")" || die "cannot check database $target"
  case "$state" in
    missing) echo "  $db -> $target   (new database)" ;;
    empty)   echo "  $db -> $target   (existing, empty)" ;;
    data)
      if [ "$REPLACE" = 1 ]; then echo "  $db -> $target   REPLACES existing data (old copy is kept)"
      else blocked="$blocked $target"; fi ;;
  esac
done
[ -z "$blocked" ] || die "these databases already have data:$blocked (use --replace, or --into another name)"

if [ "$YES" != 1 ]; then
  [ -t 0 ] || die "not a terminal: pass --yes to confirm"
  echo
  printf 'Type yes to restore: '
  read -r answer
  [ "$answer" = yes ] || die "aborted"
fi

RUN="$(date +%Y%m%d%H%M%S)"

restore_one() {
  local db="$1" target="${INTO:-$1}" owner encoding collate ctype state into old tables
  IFS="$TAB" read -r _ owner encoding collate ctype <<<"$(row_of "$db")"
  log "$db -> $target"
  state="$(state_of "$target")" || return 1
  [ "$state" != data ] || [ "$REPLACE" = 1 ] || { echo "$target got data since the check; not touched" >&2; return 1; }

  upload "$DIR/$db.dump" "$RDIR/$db.dump" || return 1

  if [ "$state" = empty ]; then
    into="$target"                       # single transaction: a failure leaves it empty
  else
    into="${target:0:40}_restore_$RUN"
    SCRATCH="$into"
    sql "create database \"$into\" owner \"$owner\" template template0
         encoding '$encoding' lc_collate '$collate' lc_ctype '$ctype'" >/dev/null || return 1
  fi

  pod_job "restore-$db" 'pg_restore -U postgres -d "$2" --single-transaction --exit-on-error "$1"
                         psql -X -U postgres -d "$2" -qc ANALYZE' "$RDIR/$db.dump" "$into" || return 1
  pod rm -f "$RDIR/$db.dump" >/dev/null || true
  tables="$(sql "select count(*) from information_schema.tables where table_type = 'BASE TABLE'
                 and table_schema not in ('pg_catalog', 'information_schema')" "$into")" || return 1

  if [ "$state" = missing ]; then
    sql "alter database \"$into\" rename to \"$target\"" >/dev/null || return 1
  elif [ "$state" = data ]; then
    old="${target:0:41}_before_$RUN"
    # Inside the pod, so a dropped connection cannot stop it halfway. On failure the old database gets its name back.
    SCRATCH_KEEP="$SCRATCH"; SCRATCH=""     # never drop it while the swap may have renamed things
    pod_job "swap-$db" 'q() { psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres -Atc "$1"; }
      if q "alter database \"$1\" allow_connections false" &&
         q "select pg_terminate_backend(pid) from pg_stat_activity where datname = '\''$1'\'' and pid <> pg_backend_pid()" &&
         q "alter database \"$1\" rename to \"$3\"" &&
         q "alter database \"$2\" rename to \"$1\""; then exit 0; fi
      q "alter database \"$3\" rename to \"$1\"" || true
      q "alter database \"$1\" allow_connections true"
      exit 1' "$target" "$into" "$old" \
      || { echo "swap failed; check: database $target (old), $SCRATCH_KEEP (restored copy)" >&2; return 1; }
    log "  old data kept as $old. When you no longer need it:"
    echo "    kubectl -n $PG_NAMESPACE exec $POD -c postgres -- psql -U postgres -c 'DROP DATABASE \"$old\"'"
  fi
  SCRATCH=""
  log "  ok   $target restored, $tables tables"
}

failed=""
for db in $DBS; do
  if ! restore_one "$db"; then
    failed="$failed $db"
    if [ -n "$SCRATCH" ]; then sql "drop database if exists \"$SCRATCH\" with (force)" >/dev/null || true; SCRATCH=""; fi
  fi
done
[ -z "$failed" ] || die "failed:$failed"
log "restore complete"
