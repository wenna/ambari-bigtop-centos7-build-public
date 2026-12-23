#!/usr/bin/env bash
# Disposable CI VM only. Restore logical copies to unique databases on the same server.
set -euo pipefail
umask 077
[[ $(hostname -f) == bd001.field.test && -e /etc/bigtop-kdc/complete ]]
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pg=(docker exec -i bigtop-field-db)
psql=(psql -XAtq -v ON_ERROR_STOP=1 -U postgres)
for db in ambari hive ranger; do
  case $db in
    ambari) query="SELECT cluster_id,cluster_name FROM clusters ORDER BY 1";;
    hive) query='SELECT "SCHEMA_VERSION" FROM "VERSION"; SELECT "NAME" FROM "DBS" ORDER BY 1';;
    ranger) query="SELECT id,name FROM x_service ORDER BY 1";;
  esac
  dest=ha_restore_${db}_$(tr -d '-' < /proc/sys/kernel/random/uuid)
  start=$SECONDS
  "${pg[@]}" pg_dump -U postgres -Fc "$db" > "$tmp/$db.dump"
  test -s "$tmp/$db.dump"
  restore=$SECONDS
  owner=$("${pg[@]}" "${psql[@]}" -d postgres -c "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname='$db'")
  test -n "$owner"
  "${pg[@]}" createdb -U postgres -T template0 -O "$owner" "$dest"
  "${pg[@]}" pg_restore -U postgres --single-transaction --exit-on-error -d "$dest" < "$tmp/$db.dump"
  for name in "$db" "$dest"; do
    "${pg[@]}" "${psql[@]}" -d "$name" -c "$query" > "$tmp/$name.rows"
    "${pg[@]}" "${psql[@]}" -d "$name" -c "SELECT schemaname,tablename FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1,2" > "$tmp/$name.tables"
  done
  for ext in rows tables; do
    test -s "$tmp/$db.$ext"
    cmp "$tmp/$db.$ext" "$tmp/$dest.$ext"
  done
  echo "DB_RESTORE_OK $db tables=$(wc -l < "$tmp/$db.tables") sample_rows=$(wc -l < "$tmp/$db.rows") restore_check_s=$((SECONDS-restore)) total_s=$((SECONDS-start))"
  "${pg[@]}" dropdb -U postgres "$dest"
done
