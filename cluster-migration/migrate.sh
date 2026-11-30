#!/usr/bin/env bash
# Move what lives only inside a Kubernetes cluster to another cluster: Secrets made by hand, namespace labels,
# PostgreSQL databases and volume contents. The platform and the applications are deployed on the new cluster from
# Git by their own pipelines (README.md); this moves the rest. What moves, and between which clusters, is in
# migrate.conf. GitHub runs it with the workflow "Migrate cluster"; it runs the same way from a terminal.
#
#   ./migrate.sh check                   read-only: both clusters, images for the new CPU type, everything listed exists
#   ./migrate.sh secrets [--force]       namespace labels and SECRETS to the new cluster; --force overwrites Secrets
#   ./migrate.sh stop old|new [ITEM...]  stop what STOP lists (or only these items) on the old or the new cluster
#   ./migrate.sh databases [--yes]       copy DATABASES from the old cluster to the new one (--yes: do not ask)
#   ./migrate.sh volumes                 copy VOLUMES; what uses them must be stopped on both clusters
#   ./migrate.sh start old|new [ITEM...] start again what "stop" stopped there
#   ./migrate.sh compare                 workloads of the old cluster that are missing or not ready on the new one
#
# "stop" writes what it changed on the object itself (annotation cluster-migration/stopped), so "start" puts back
# exactly that, from any machine, however long after.
# Settings: migrate.conf next to this script, or CONF=<file>. Copies are kept in backups/ (databases) and data/
# (volumes) next to this script, or BACKUP_ROOT and DATA_DIR; Git ignores both.

# Started as "sh migrate.sh": sh is a POSIX shell (or bash in POSIX mode), which cannot run this. Start again in bash.
if [ -z "${BASH_VERSION:-}" ] || case ":${SHELLOPTS:-}:" in *:posix:*) true ;; *) false ;; esac; then
  [ -z "${PGBACKUP_REEXEC:-}" ] || { echo "ERROR: needs bash, not in POSIX mode" >&2; exit 1; }
  export PGBACKUP_REEXEC=1
  exec bash "$0" "$@"
fi
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="${CONF:-$HERE/migrate.conf}"
[ -f "$CONF" ] || { echo "ERROR: no settings file $CONF" >&2; exit 1; }
. "$CONF"
. "$HERE/lib.sh"   # log, die, pod, pod_job, download, upload: chunked, checked transfers through kubectl exec

export BACKUP_ROOT="${BACKUP_ROOT:-$HERE/backups}"
DATA_DIR="${DATA_DIR:-$HERE/data}"
ANN=cluster-migration/stopped                # on each object "stop" changed: the value "start" puts back
HELPER_IMAGE="${HELPER_IMAGE:-busybox:1.38.0}"
HELPER=migrate-volume                        # the pod that mounts a volume while it is copied
TMP="$(mktemp -d "${TMPDIR:-/tmp}/migrate.XXXXXX")"
HELPER_AT=""                                 # "<context> <namespace>" of a helper pod to delete on exit

cleanup() {
  [ -z "$HELPER_AT" ] || kubectl --context "${HELPER_AT% *}" -n "${HELPER_AT#* }" delete pod "$HELPER" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Lists from migrate.conf may be empty; "${A[@]+"${A[@]}"}" expands an empty array without tripping set -u.
KC() { local c="$1"; shift; kubectl --context "$c" "$@"; }
side() { case "${1:-}" in old) echo "$FROM" ;; new) echo "$TO" ;; *) die "say old or new" ;; esac; }
arches() { KC "$1" get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{"\n"}{end}' | sort -u | xargs; }
split_item() { NS_="${1%%/*}"; local r="${1#*/}"; KIND_="${r%%/*}"; NAME_="${r#*/}"; }   # ns/kind/name
resource() { case "$1" in application) echo applications.argoproj.io ;; scaledobject) echo scaledobjects.keda.sh ;; *) echo "$1" ;; esac; }

# psql on a cluster's PostgreSQL primary (fails when the cluster has none yet).
pg_q() {
  local p
  p="$(KC "$1" -n "$PG_NAMESPACE" get clusters.postgresql.cnpg.io "$PG_CLUSTER" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)" \
    && [ -n "$p" ] || return 1
  KC "$1" -n "$PG_NAMESPACE" exec "$p" -c postgres -- psql -X -U postgres -d postgres -Atc "$2"
}

# The namespaces of everything migrate.conf lists.
listed_namespaces() {
  printf '%s\n' ${SECRETS[@]+"${SECRETS[@]}"} ${VOLUMES[@]+"${VOLUMES[@]}"} ${STOP[@]+"${STOP[@]}"} | cut -d/ -f1 | sort -u
}

# label_diff NAMESPACE (on both clusters): "add k=v" for each label of the old cluster's namespace the new one lacks,
# "differs k=v" for one the new one has with another value.
label_diff() {
  jq -rn --argjson a "$(KC "$FROM" get namespace "$1" -o json | jq '.metadata.labels // {}')" \
         --argjson b "$(KC "$TO" get namespace "$1" -o json | jq '.metadata.labels // {}')" '
    $a | del(."kubernetes.io/metadata.name") | to_entries[] | .key as $k | .value as $v
    | if ($b | has($k) | not) then "add \($k)=\($v)"
      elif $b[$k] != $v then "differs \($k)=\($v)"
      else empty end'
}

# saved CONTEXT RESOURCE: what "stop" saved on the object NS_/NAME_ (fails when it was not stopped by this script).
saved() {
  KC "$1" -n "$NS_" get "$2" "$NAME_" -o json 2>/dev/null \
    | jq -er --arg a "$ANN" '.metadata.annotations[$a] // null | values'
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_check() {
  local c bad=0 s v item n out img want d
  for c in "$FROM" "$TO"; do
    out="$(KC "$c" get nodes --no-headers 2>&1)" || die "cannot reach cluster $c: $out"
    log "$c: $(grep -c ' Ready ' <<<"$out") of $(wc -l <<<"$out" | tr -d ' ') nodes ready, CPU $(arches "$c")"
  done

  want="$(arches "$TO")"
  if [ "$(arches "$FROM")" = "$want" ]; then
    log "images: same CPU type on both clusters, nothing to check"
  elif ! command -v docker >/dev/null; then
    log "images: docker not found, so the CPU check is skipped"
  else
    out="$(images_in_use "$FROM")"
    log "images: checking the $(wc -l <<<"$out" | tr -d ' ') images used on $FROM for a $want build (a minute or two)"
    n=0
    for img in $out; do   # eight registry lookups at a time: some registries take 20 s each
      check_image "$img" "$want" >"$TMP/image.$n" &
      n=$((n + 1)); [ $((n % 8)) != 0 ] || wait
    done
    wait
    if [ "$n" -gt 0 ]; then
      cat "$TMP"/image.* | sort
      ! grep -qE 'MISSING|CHECK' "$TMP"/image.* || bad=1
    fi
  fi

  log "namespaces (labels: Istio injection, Pod Security, ...)"
  for s in $(listed_namespaces); do
    if ! KC "$FROM" get namespace "$s" >/dev/null 2>&1; then echo "    MISSING  namespace $s on $FROM"; bad=1
    elif ! KC "$TO" get namespace "$s" >/dev/null 2>&1; then echo "    waiting  $s: no such namespace on $TO yet"
    elif ! d="$(label_diff "$s")"; then echo "    ?        $s: cannot compare its labels"; bad=1
    elif [ -z "$d" ]; then echo "    ok       $s"
    else
      grep -q '^add ' <<<"$d" && echo "    labels   $s: missing $(sed -n 's/^add //p' <<<"$d" | xargs) (\"secrets\" adds them)"
      grep -q '^differs ' <<<"$d" && echo "    labels   $s: on $FROM $(sed -n 's/^differs //p' <<<"$d" | xargs), different on $TO (not changed)"
    fi
  done

  log "secrets"
  for s in ${SECRETS[@]+"${SECRETS[@]}"}; do
    if ! KC "$FROM" -n "${s%%/*}" get secret "${s#*/}" >/dev/null 2>&1; then echo "    MISSING  $s on $FROM"; bad=1
    elif KC "$TO" -n "${s%%/*}" get secret "${s#*/}" >/dev/null 2>&1; then echo "    ok       $s (already on $TO)"
    else echo "    to copy  $s"; fi
  done

  log "databases"
  for s in ${DATABASES[@]+"${DATABASES[@]}"}; do
    if [ "$(pg_q "$FROM" "select count(*) from pg_database where datname = '$s'" 2>/dev/null)" != 1 ]; then
      echo "    MISSING  $s on $FROM"; bad=1
    elif ! v="$(pg_q "$TO" "select (select count(*) from pg_roles where rolname = '$s') || '/' ||
                (select count(*) from pg_database where datname = '$s')" 2>/dev/null)"; then
      echo "    waiting  $s: no PostgreSQL cluster $PG_NAMESPACE/$PG_CLUSTER on $TO yet"
    elif [ "$v" = 1/1 ]; then echo "    ok       $s (role and database exist on $TO)"
    else echo "    waiting  $s: role or database missing on $TO (postgres_databases in the platform Terraform)"; fi
  done

  log "volumes"
  for s in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
    if ! v="$(KC "$FROM" -n "${s%%/*}" get pvc "${s#*/}" -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null)"; then
      echo "    MISSING  $s on $FROM"; bad=1
    elif KC "$TO" -n "${s%%/*}" get pvc "${s#*/}" >/dev/null 2>&1; then echo "    ok       $s ($v)"
    else echo "    waiting  $s ($v): no such claim on $TO yet (deploy the application there first)"; fi
  done

  log "stop list (\"stopped\": stopped by this script, \"start\" puts it back)"
  for item in ${STOP[@]+"${STOP[@]}"}; do
    split_item "$item"; n=""
    for c in "$FROM" "$TO"; do
      KC "$c" -n "$NS_" get "$(resource "$KIND_")" "$NAME_" >/dev/null 2>&1 || continue
      if saved "$c" "$(resource "$KIND_")" >/dev/null; then n="$n $c (stopped)"; else n="$n $c"; fi
    done
    case "$n" in *" $FROM"*) echo "    ok       $item (on:$n)" ;; *) echo "    MISSING  $item on $FROM"; bad=1 ;; esac
  done
  [ "$bad" = 0 ] && log "check passed" || { log "check found problems (above)"; return 1; }
}

# check_image IMAGE ARCH...: prints a line when the image may not run on those CPU types.
check_image() {
  local img="$1" ref out a; shift
  ref="$img"
  case "$img" in *@sha256:*) ref="${img%%@*}"; ref="${ref%:*}@${img#*@}" ;; esac   # docker cannot read tag@digest
  out="$(docker manifest inspect "$ref" 2>/dev/null)" || { echo "    ?        $img (could not read it)"; return 0; }
  if jq -e .manifests >/dev/null <<<"$out"; then
    for a in "$@"; do
      jq -e --arg a "$a" '.manifests[] | select(.platform.architecture == $a)' >/dev/null <<<"$out" \
        || echo "    MISSING  $img has no $a build"
    done
  else
    echo "    CHECK    $img is built for one CPU type only (probably not $*)"
  fi
}

# Every image a pod or CronJob uses, outside SKIP_NAMESPACES.
images_in_use() {
  local skip
  skip="$(printf '%s\n' ${SKIP_NAMESPACES[@]+"${SKIP_NAMESPACES[@]}"} | jq -R . | jq -cs .)"
  KC "$1" get pods,cronjobs -A -o json | jq -r --argjson skip "$skip" '.items[]
    | select(.metadata.namespace as $n | $skip | index($n) | not)
    | (.spec.jobTemplate.spec.template.spec // .spec) | ((.containers // []) + (.initContainers // []))[] | .image' | sort -u
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_secrets() {
  local force=0 s ns verb failed=""
  [ "${1:-}" = --force ] && force=1
  log "namespaces"
  for ns in $(listed_namespaces); do sync_namespace "$ns" || failed="$failed namespace/$ns"; done
  log "secrets"
  for s in ${SECRETS[@]+"${SECRETS[@]}"}; do
    ns="${s%%/*}"
    KC "$FROM" -n "$ns" get secret "${s#*/}" >/dev/null 2>&1 || { echo "    MISSING $s on $FROM"; failed="$failed $s"; continue; }
    KC "$TO" get namespace "$ns" >/dev/null 2>&1 || { failed="$failed $s"; continue; }
    verb=create
    if KC "$TO" -n "$ns" get secret "${s#*/}" >/dev/null 2>&1; then
      [ "$force" = 1 ] || { echo "    skip  $s: already on $TO (--force overwrites it)"; continue; }
      verb=replace
    fi
    # Straight from one cluster to the other: the values never touch the disk.
    KC "$FROM" -n "$ns" get secret "${s#*/}" -o json \
      | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields,
                .metadata.ownerReferences, .metadata.annotations."kubectl.kubernetes.io/last-applied-configuration")' \
      | KC "$TO" "$verb" -f - >/dev/null && echo "    ok    $s" || { echo "    FAIL  $s"; failed="$failed $s"; }
  done
  [ -z "$failed" ] || die "not copied:$failed"
}

# A namespace a Secret goes into is created on the new cluster with the old one's labels; one that exists there gets
# the labels it lacks (Istio injection, Pod Security, ...). A label with another value there is left alone.
sync_namespace() {
  local ns="$1" what l d
  KC "$FROM" get namespace "$ns" >/dev/null 2>&1 || { echo "    MISSING namespace $ns on $FROM"; return 0; }
  if ! KC "$TO" get namespace "$ns" >/dev/null 2>&1; then
    printf '%s\n' ${SECRETS[@]+"${SECRETS[@]}"} | grep -q "^$ns/" \
      || { echo "    -     $ns: not on $TO yet (its application or the platform makes it)"; return 0; }
    KC "$FROM" get namespace "$ns" -o json \
      | jq '{apiVersion, kind, metadata: {name: .metadata.name,
             labels: (.metadata.labels // {} | del(."kubernetes.io/metadata.name"))}}' \
      | KC "$TO" create -f - >/dev/null || { echo "    FAIL  namespace $ns"; return 1; }
    echo "    ok    $ns created (labels copied)"
    return 0
  fi
  d="$(label_diff "$ns")" || { echo "    FAIL  $ns: cannot compare its labels"; return 1; }
  [ -n "$d" ] || { echo "    ok    $ns"; return 0; }
  while read -r what l; do
    case "$what" in
      add) KC "$TO" label namespace "$ns" "$l" >/dev/null || { echo "    FAIL  $ns: label $l"; return 1; }
           echo "    ok    $ns: label $l added" ;;
      differs) echo "    note  $ns: label $l on $FROM, another value on $TO (not changed)" ;;
    esac
  done <<<"$d"
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_stop() {
  local ctx item; ctx="$(side "${1:-}")"; shift
  [ $# -gt 0 ] || set -- ${STOP[@]+"${STOP[@]}"}
  for item in "$@"; do split_item "$item"; known_kind "$item"; done
  log "stopping on $ctx"
  for item in "$@"; do stop_item "$ctx" "$item"; done
  wait_stopped "$ctx" "$@"
}

cmd_start() {
  local ctx i items; ctx="$(side "${1:-}")"; shift
  [ $# -gt 0 ] || set -- ${STOP[@]+"${STOP[@]}"}
  for i in "$@"; do split_item "$i"; known_kind "$i"; done
  items=("$@")
  log "starting on $ctx"
  for ((i = ${#items[@]} - 1; i >= 0; i--)); do start_item "$ctx" "${items[$i]}"; done   # reverse order
}

known_kind() {
  case "$KIND_" in application|cronjob|scaledobject|deployment|statefulset) ;;
    *) die "unknown kind in $1 (<namespace>/<kind>/<name>, kind: application, cronjob, scaledobject, deployment, statefulset)" ;;
  esac
}

# The value to put back is saved once, on the object, before it is changed: stopping twice never loses it.
stop_item() {
  local ctx="$1" r v; split_item "$2"; r="$(resource "$KIND_")"
  KC "$ctx" -n "$NS_" get "$r" "$NAME_" >/dev/null 2>&1 || { echo "    -  $2: not on $ctx"; return 0; }
  if ! saved "$ctx" "$r" >/dev/null; then
    case "$KIND_" in
      application)  v="$(KC "$ctx" -n "$NS_" get "$r" "$NAME_" -o json | jq -c '.spec.syncPolicy // {}')" ;;
      cronjob)      v="$(KC "$ctx" -n "$NS_" get "$r" "$NAME_" -o jsonpath='{.spec.suspend}')" ;;
      scaledobject) v="$(KC "$ctx" -n "$NS_" get "$r" "$NAME_" -o jsonpath='{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}')" ;;
      *)            v="$(KC "$ctx" -n "$NS_" get "$r" "$NAME_" -o jsonpath='{.spec.replicas}')" ;;
    esac
    KC "$ctx" -n "$NS_" annotate "$r" "$NAME_" "$ANN=$v" >/dev/null
  fi
  case "$KIND_" in
    application)  KC "$ctx" -n "$NS_" patch "$r" "$NAME_" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null ;;
    cronjob)      KC "$ctx" -n "$NS_" patch "$r" "$NAME_" -p '{"spec":{"suspend":true}}' >/dev/null ;;
    scaledobject) KC "$ctx" -n "$NS_" annotate "$r" "$NAME_" autoscaling.keda.sh/paused-replicas=0 --overwrite >/dev/null ;;
    *)            KC "$ctx" -n "$NS_" scale "$r" "$NAME_" --replicas=0 >/dev/null ;;
  esac
  echo "    ok $2"
}

start_item() {
  local ctx="$1" r v; split_item "$2"; r="$(resource "$KIND_")"
  v="$(saved "$ctx" "$r")" || { echo "    -  $2: not stopped by this script on $ctx"; return 0; }
  case "$KIND_" in
    application)  KC "$ctx" -n "$NS_" patch "$r" "$NAME_" --type merge -p "{\"spec\":{\"syncPolicy\":$v}}" >/dev/null ;;
    cronjob)      KC "$ctx" -n "$NS_" patch "$r" "$NAME_" -p "{\"spec\":{\"suspend\":${v:-false}}}" >/dev/null ;;
    scaledobject) if [ -n "$v" ]; then KC "$ctx" -n "$NS_" annotate "$r" "$NAME_" "autoscaling.keda.sh/paused-replicas=$v" --overwrite >/dev/null
                  else KC "$ctx" -n "$NS_" annotate "$r" "$NAME_" autoscaling.keda.sh/paused-replicas- >/dev/null; fi ;;
    *)            KC "$ctx" -n "$NS_" scale "$r" "$NAME_" --replicas="${v:-1}" >/dev/null ;;
  esac
  KC "$ctx" -n "$NS_" annotate "$r" "$NAME_" "$ANN-" >/dev/null
  echo "    ok $2"
}

# Waits until the stopped workloads have no pods and no Job runs in their namespaces (flow runs, CronJob runs).
wait_stopped() {
  local ctx="$1" item busy t target nss=""; shift
  for ((t = 0; t <= 600; t += 5)); do
    busy=""
    for item in "$@"; do
      split_item "$item"
      case "$KIND_" in
        deployment|statefulset) target="$KIND_/$NAME_" ;;
        scaledobject) target="deployment/$(KC "$ctx" -n "$NS_" get "$(resource "$KIND_")" "$NAME_" -o jsonpath='{.spec.scaleTargetRef.name}' 2>/dev/null)" ;;
        cronjob) case " $nss " in *" $NS_ "*) ;; *) nss="$nss $NS_" ;; esac; continue ;;
        *) continue ;;
      esac
      [ "${target#*/}" != "" ] || continue
      [ "$(KC "$ctx" -n "$NS_" get "$target" -o jsonpath='{.status.replicas}' 2>/dev/null)" -gt 0 ] 2>/dev/null \
        && busy="$busy $NS_/$target"
    done
    for item in $nss; do
      [ "$(KC "$ctx" -n "$item" get jobs -o jsonpath='{range .items[*]}{.status.active}{"\n"}{end}' 2>/dev/null | grep -c '[1-9]')" = 0 ] \
        || busy="$busy $item/jobs"
    done
    [ -n "$busy" ] || { log "stopped on $ctx"; return 0; }
    [ $((t % 30)) = 0 ] && log "  still running:$busy"
    sleep 5
  done
  die "still running on $ctx after 10 minutes:$busy (run stop again to keep waiting)"
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_databases() {
  local yes="" item stopped=0
  [ "${1:-}" = --yes ] && yes=--yes
  [ -n "${DATABASES[*]:-}" ] || { log "no DATABASES in $CONF"; return 0; }
  for item in ${STOP[@]+"${STOP[@]}"}; do
    split_item "$item"; ! saved "$FROM" "$(resource "$KIND_")" >/dev/null || { stopped=1; break; }
  done
  [ "$stopped" = 1 ] || log "WARNING: nothing is stopped on $FROM: what is written after the backup will not reach $TO"
  KUBE_CONTEXT="$FROM" PG_NAMESPACE="$PG_NAMESPACE" PG_CLUSTER="$PG_CLUSTER" "$HERE/backup.sh" "${DATABASES[@]}"
  # --replace only matters for a database that already has data (a trial run): the old copy is kept as <db>_before_<time>.
  KUBE_CONTEXT="$TO" PG_NAMESPACE="$PG_NAMESPACE" PG_CLUSTER="$PG_CLUSTER" "$HERE/restore.sh" latest "${DATABASES[@]}" --replace $yes
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_volumes() {
  local dir v failed=""
  dir="$DATA_DIR/$(date +%Y-%m-%d_%H%M%S)"
  for v in ${VOLUMES[@]+"${VOLUMES[@]}"}; do
    mkdir -p "$dir"
    log "$v"
    copy_volume "${v%%/*}" "${v#*/}" "$dir/${v%%/*}_${v#*/}.tgz" || { log "  FAIL  $v"; failed="$failed $v"; }
  done
  [ -z "$failed" ] || die "not copied:$failed"
  [ -z "${VOLUMES[*]:-}" ] || log "volumes copied; the archives stay in $dir"
}

copy_volume() {
  local ns="$1" pvc="$2" file="$3" c users start rc
  start=$(date +%s)
  for c in "$FROM" "$TO"; do
    KC "$c" -n "$ns" get pvc "$pvc" >/dev/null 2>&1 || { echo "  no claim $ns/$pvc on $c" >&2; return 1; }
    users="$(KC "$c" -n "$ns" get pods -o json | jq -r --arg c "$pvc" --arg h "$HELPER" '.items[]
      | select(.metadata.name != $h and (.status.phase == "Running" or .status.phase == "Pending"))
      | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $c)) | .metadata.name')"
    [ -z "$users" ] || { echo "  in use on $c by: $(echo $users) (stop it first: stop old|new)" >&2; return 1; }
  done
  # Out of the old cluster: a gzipped tar, downloaded in checked chunks.
  rc=0
  helper_start "$FROM" "$ns" "$pvc" true \
    && pod_job pack 'tar -czf /work/data.tgz -C /data .' && download /work/data.tgz "$file" || rc=1
  helper_stop
  [ "$rc" = 0 ] || return 1
  log "  packed and downloaded $(du -h "$file" | cut -f1 | tr -d ' ')"
  # Into the new cluster: what the claim held before is replaced (owners and modes come from the archive).
  helper_start "$TO" "$ns" "$pvc" false && upload "$file" /work/data.tgz \
    && pod_job unpack 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +; tar -xzf /work/data.tgz -C /data' || rc=1
  helper_stop
  [ "$rc" = 0 ] || return 1
  log "  ok in $(($(date +%s) - start))s"
}

# A small pod that mounts the claim at /data (read-only on the old cluster) with scratch space at /work. lib.sh's
# pod/pod_job/download/upload then work in it.
helper_start() {
  CTX="$1" NS="$2" POD="$HELPER" CONTAINER=helper RDIR=/work
  K delete pod "$POD" --ignore-not-found >/dev/null
  K create -f - >/dev/null <<EOF || return 1
apiVersion: v1
kind: Pod
metadata:
  name: $HELPER
  labels: { app.kubernetes.io/managed-by: cluster-migration }
  annotations: { sidecar.istio.io/inject: "false" }
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
    - name: helper
      image: $HELPER_IMAGE
      command: ["sleep", "86400"]
      resources: { requests: { cpu: 50m, memory: 64Mi }, limits: { memory: 512Mi } }
      volumeMounts:
        - { name: data, mountPath: /data, readOnly: $4 }
        - { name: work, mountPath: /work }
  volumes:
    - name: data
      persistentVolumeClaim: { claimName: $3, readOnly: $4 }
    - name: work
      emptyDir: {}
EOF
  HELPER_AT="$1 $2"
  K wait --for=condition=Ready "pod/$POD" --timeout=300s >/dev/null || { echo "  helper pod did not start on $1" >&2; return 1; }
}

helper_stop() {
  K delete pod "$POD" --ignore-not-found --wait=false >/dev/null || true
  HELPER_AT=""
}

# ---------------------------------------------------------------------------------------------------------------------
cmd_compare() {
  local ns obj j ready problems=0 total=0
  for ns in $(KC "$FROM" get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    case " ${SKIP_NAMESPACES[*]:-} " in *" $ns "*) continue ;; esac
    KC "$TO" get namespace "$ns" >/dev/null 2>&1 || { echo "    MISSING    namespace $ns"; problems=$((problems + 1)); continue; }
    for obj in $(KC "$FROM" -n "$ns" get deployments,statefulsets,daemonsets,cronjobs -o name); do
      total=$((total + 1))
      # Scaled to 0 on the old cluster too: nothing to compare.
      [ "$(KC "$FROM" -n "$ns" get "$obj" -o jsonpath='{.spec.replicas}' 2>/dev/null)" != 0 ] || continue
      if ! j="$(KC "$TO" -n "$ns" get "$obj" -o json 2>/dev/null)"; then
        echo "    MISSING    $ns/$obj"; problems=$((problems + 1)); continue
      fi
      ready="$(jq -r 'if .kind == "CronJob" then "ok"
        elif .kind == "DaemonSet" then (if .status.numberReady == .status.desiredNumberScheduled then "ok" else "\(.status.numberReady // 0)/\(.status.desiredNumberScheduled)" end)
        elif (.spec.replicas // 1) == 0 then "scaled to 0"
        elif (.status.readyReplicas // 0) == .spec.replicas then "ok" else "\(.status.readyReplicas // 0)/\(.spec.replicas)" end' <<<"$j")"
      [ "$ready" = ok ] || { echo "    $(printf '%-10s' "$ready") $ns/$obj"; problems=$((problems + 1)); }
    done
  done
  log "$total workloads on $FROM; $problems problem(s) on $TO"
  [ "$problems" = 0 ]
}

# ---------------------------------------------------------------------------------------------------------------------
case "${1:-}" in
  check|secrets|stop|start|databases|volumes|compare) cmd="$1"; shift; "cmd_$cmd" "$@" ;;
  -h|--help|"") awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0" ;;
  *) die "unknown step $1 (--help)" ;;
esac
