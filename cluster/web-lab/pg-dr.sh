#!/usr/bin/env bash
# Only for disposable lab databases. Never connect to the application DB for writes.
set -euo pipefail
umask 077
mode=${1:-field}
image=offline/postgres:15
case "$mode" in
  field)
    [[ $# == 0 && $(hostname -f) == bd001.field.test && -f /etc/bigtop-kdc/complete ]]
    [[ $(docker inspect -f '{{.State.Running}}' bigtop-field-db) == true ]]
    export_dir=/var/lib/field-evac
    mkdir -m 700 "$export_dir"
    ;;
  sample)
    [[ $# == 1 && ${GITHUB_ACTIONS:-} == true && $EUID -ne 0 ]]
    ;;
  evacuated)
    [[ $# == 2 && ${GITHUB_ACTIONS:-} == true && $EUID -ne 0 ]]
    export_dir=$(realpath -e "$2")
    [[ -d $export_dir && $(stat -c '%u:%a' "$export_dir") == "$EUID:700" ]]
    ;;
  *) exit 2 ;;
esac
work=$(mktemp -d)
if [[ $mode == sample ]]; then export_dir="$work/backup"; mkdir "$export_dir"; fi
tag=dr-$(cat /proc/sys/kernel/random/uuid)
primary=$tag-p
standby=$tag-s
recovery=$tag-r
network=$tag-net
stage=init
cleanup() {
  local result=$?
  set +e
  for c in "$primary" "$standby" "$recovery"; do
    if [[ $(docker inspect -f '{{index .Config.Labels "field.dr"}}' "$c" 2>/dev/null) == "$tag" ]]; then
      docker rm -fv "$c" >/dev/null || result=1
    fi
  done
  if [[ $mode != evacuated ]] && docker network inspect "$network" >/dev/null 2>&1; then
    docker network rm "$network" >/dev/null || result=1
  fi
  rm -rf -- "$work"
  if (( result )); then echo "PG_DR failed mode=$mode stage=$stage" >&2; else echo "PG_DR completed mode=$mode"; fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
export POSTGRES_PASSWORD
POSTGRES_PASSWORD=$(cat /proc/sys/kernel/random/uuid)
dbs=(ambari hive ranger)
declare -A query
query[ambari]='SELECT cluster_id,cluster_name FROM clusters ORDER BY 1'
query[hive]='SELECT "SCHEMA_VERSION" FROM "VERSION"; SELECT "NAME" FROM "DBS" ORDER BY 1'
query[ranger]='SELECT id,name FROM x_service ORDER BY 1'
tables="SELECT schemaname,tablename FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1,2"
probe="SELECT phase,count(*),sum(seq) FROM public.field_dr_marker GROUP BY phase ORDER BY phase"
sql() {
  docker exec "$1" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$2" -c "$3"
}
wait_db() {
  local i
  for i in {1..90}; do
    if docker exec "$1" sh -ec 'test "$(cat /proc/1/comm)" = postgres && pg_isready -U postgres -q' >/dev/null 2>&1 &&
       [[ $(sql "$1" postgres 'SELECT pg_is_in_recovery()' 2>/dev/null) == "$2" ]]; then
      [[ $(sql "$1" postgres 'SHOW server_version_num') =~ ^15[0-9]{4}$ ]]
      return
    fi
    sleep 1
  done
  return 1
}
fresh_db() {
  docker run -d --name "$1" --label "field.dr=$tag" --network "$2" -e POSTGRES_PASSWORD \
    "$image" -c shared_buffers=16MB -c max_connections=30 -c wal_level=replica >/dev/null
  wait_db "$1" f
  sql "$1" postgres 'CREATE ROLE ambari; CREATE ROLE hive_catalog; CREATE ROLE ranger;'
  local db owner
  for db in "${dbs[@]}"; do
    owner=$db
    if [[ $db == hive ]]; then owner=hive_catalog; fi
    docker exec "$1" createdb -U postgres -T template0 -O "$owner" "$db"
  done
}
load_db() {
  docker exec -i "$1" pg_restore -U postgres --single-transaction --exit-on-error -d "$2" \
    < "$3/$2.dump" 2>"$work/restore.err"
}
snapshot() {
  local c=$1 db=$2 dest=$3
  sql "$c" "$db" "$tables" > "$dest/$db.tables"
  sql "$c" "$db" "${query[$db]}" > "$dest/$db.rows"
  [[ -s $dest/$db.tables && -s $dest/$db.rows ]]
}
compare_snapshot() {
  snapshot "$1" "$2" "$work"
  cmp -s "$work/$2.tables" "$3/$2.tables"
  cmp -s "$work/$2.rows" "$3/$2.rows"
}
report() {
  echo "PG_DR $1 db=$2 tables=$(wc -l < "$work/$2.tables") sample_rows=$(wc -l < "$work/$2.rows")"
}

if [[ $mode != evacuated ]]; then
  stage=private-network
  docker network create --internal "$network" >/dev/null
  stage=primary
  fresh_db "$primary" "$network"
  if [[ $mode == sample ]]; then
    sql "$primary" ambari "CREATE TABLE clusters(cluster_id int,cluster_name text); INSERT INTO clusters VALUES (1,'sample')"
    sql "$primary" hive 'CREATE TABLE "VERSION"("SCHEMA_VERSION" int); INSERT INTO "VERSION" VALUES (1); CREATE TABLE "DBS"("NAME" int); INSERT INTO "DBS" VALUES (42)'
    sql "$primary" ranger "CREATE TABLE x_service(id int,name text); INSERT INTO x_service VALUES (1,'sample')"
  else
    mkdir "$work/source"
    for db in "${dbs[@]}"; do
      stage=copy-$db
      snapshot bigtop-field-db "$db" "$work/source"
      docker exec bigtop-field-db pg_dump -U postgres -Fc "$db" > "$work/source/$db.dump"
      load_db "$primary" "$db" "$work/source"
      compare_snapshot "$primary" "$db" "$work/source"
      report field-copy "$db"
    done
  fi
  stage=base-backup
  export PGPASSWORD
  PGPASSWORD=$(cat /proc/sys/kernel/random/uuid)
  printf "CREATE ROLE dr_replica LOGIN REPLICATION PASSWORD '%s';\n" "$PGPASSWORD" |
    docker exec -i "$primary" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d postgres
  docker exec -u postgres "$primary" sh -ec 'echo "host replication dr_replica all scram-sha-256" >> "$PGDATA/pg_hba.conf"'
  [[ $(sql "$primary" postgres 'SELECT pg_reload_conf()') == t ]]
  docker run -d --name "$standby" --label "field.dr=$tag" --network "$network" --user postgres \
    -e PGPASSWORD --entrypoint sh "$image" -ec '
      d=$(mktemp -d)
      pg_basebackup -U dr_replica -h "$1" -D "$d" -X stream -R -c fast -w
      exec postgres -D "$d" -c shared_buffers=16MB -c max_connections=30
    ' _ "$primary" >/dev/null
  wait_db "$standby" t
  stage=streaming
  [[ $(sql "$primary" postgres "SELECT count(*) FROM pg_stat_replication WHERE state='streaming' AND usename='dr_replica'") == 1 ]]
  mkdir "$work/base"
  # These writes happen after pg_basebackup, so a static copy cannot pass.
  for db in "${dbs[@]}"; do
    sql "$primary" "$db" "CREATE TABLE public.field_dr_marker(phase int,seq int,PRIMARY KEY(phase,seq)); INSERT INTO public.field_dr_marker SELECT 1, generate_series(1,1000)"
    snapshot "$primary" "$db" "$work/base"
  done
  lsn=$(sql "$primary" postgres 'SELECT pg_current_wal_flush_lsn()')
  [[ $lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]]
  caught_up="SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn"
  for i in {1..90}; do
    if [[ $(sql "$standby" postgres "$caught_up") == t ]]; then break; fi
    sleep 1
  done
  [[ $(sql "$standby" postgres "$caught_up") == t ]]
  for db in "${dbs[@]}"; do
    stage=replay-$db
    compare_snapshot "$standby" "$db" "$work/base"
    [[ $(sql "$standby" "$db" "$probe") == '1|1000|500500' ]]
    echo "PG_DR streaming db=$db replayed_rows=1000"
  done
  stage=switchover
  start=$SECONDS
  docker stop -t 45 "$primary" >/dev/null
  [[ $(docker inspect -f '{{.State.Running}}' "$primary") == false ]]
  [[ $(sql "$standby" postgres 'SELECT pg_promote(true,60)') == t ]]
  [[ $(sql "$standby" postgres 'SELECT pg_is_in_recovery()') == f ]]
  for db in "${dbs[@]}"; do
    stage=promoted-$db
    sql "$standby" "$db" "INSERT INTO public.field_dr_marker SELECT 2, generate_series(1,100)"
    [[ $(sql "$standby" "$db" "$probe") == $'1|1000|500500\n2|100|5050' ]]
    compare_snapshot "$standby" "$db" "$work/base"
    report promoted "$db"
  done
  echo "PG_DR primary_stopped standby_writable new_rows_per_db=100 switch_check_s=$((SECONDS-start))"
  for db in "${dbs[@]}"; do
    stage=backup-$db
    snapshot "$standby" "$db" "$export_dir"
    sql "$standby" "$db" "$probe" > "$export_dir/$db.probe"
    docker exec "$standby" pg_dump -U postgres -Fc "$db" > "$export_dir/$db.dump"
    test -s "$export_dir/$db.dump"
  done
  (cd "$export_dir" && sha256sum *.dump *.probe *.rows *.tables > SHA256SUMS)
  docker stop -t 45 "$standby" >/dev/null
  [[ $(docker inspect -f '{{.State.Running}}' "$standby") == false ]]
  echo "PG_DR backup_ready databases=3 both_stopped=yes"
fi

if [[ $mode != field ]]; then
  stage=verify-backups
  (cd "$export_dir" && sha256sum *.dump *.probe *.rows *.tables | cmp -s - SHA256SUMS)
  stage=independent-restore
  start=$SECONDS
  fresh_db "$recovery" none
  for db in "${dbs[@]}"; do
    stage=restore-$db
    load_db "$recovery" "$db" "$export_dir"
    compare_snapshot "$recovery" "$db" "$export_dir"
    sql "$recovery" "$db" "$probe" > "$work/$db.probe"
    cmp -s "$work/$db.probe" "$export_dir/$db.probe"
    [[ $(cat "$work/$db.probe") == $'1|1000|500500\n2|100|5050' ]]
    sql "$recovery" "$db" 'INSERT INTO public.field_dr_marker VALUES (3,1)'
    [[ $(sql "$recovery" "$db" 'SELECT count(*) FROM public.field_dr_marker') == 1101 ]]
    report recovered "$db"
  done
  echo "PG_DR network=none restored_rows_per_db=1100 write_ok=yes restore_check_s=$((SECONDS-start))"
fi
