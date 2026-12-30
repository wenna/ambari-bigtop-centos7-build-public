#!/usr/bin/env bash
# Final switchover of the actual Ambari / Hive / Ranger DB in a fresh disposable lab.
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${FIELD_RESILIENCE:-} == live-db && $EUID -ne 0 ]]
site=$(realpath -e "$FIELD_SITE")
[[ $site == /tmp/tmp.* && -e $site/admin ]]
pg=bigtop-live-replica
old=192.168.199.11
new=192.168.199.1
name=pg-writer.prod.example.internal
ip -4 addr show btlab | grep -Fq "inet $new/24"
vm() {
  ssh -i "$site/admin" -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$site/known_hosts" \
      -o ConnectTimeout=10 "siteadmin@$1" 'sudo -n /bin/bash -s'
}
primary() {
  printf "set -eu\ndocker exec -i bigtop-field-db psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'\n%s\nSQL\n" "$1" | vm "$old"
}
replica() {
  docker exec "$pg" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d postgres -c "$1"
}
case "$1" in
  cleanup)
    if [[ $(docker inspect --format '{{index .Config.Labels "field.live"}}' "$pg" 2>/dev/null) == "$GITHUB_RUN_ID" ]]; then
      docker rm -fv "$pg" >/dev/null
    fi
    exit 0 ;;
  sessions)
    [[ $(replica 'SELECT pg_is_in_recovery()') == f ]]
    printf '%s\n' 'test "$(docker inspect --format "{{.State.Running}}" bigtop-field-db)" = false' | vm "$old"
    replica "SELECT DISTINCT a.datname, a.usename, s.ssl FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid)
             WHERE a.datname IN ('ambari','ranger','hive') AND a.client_addr IN ('192.168.199.11','192.168.199.12','192.168.199.13') ORDER BY 1"
    exit 0 ;;
  switch) ;;
  *) exit 2 ;;
esac
stage=preflight
trap 'echo "LIVE_DB failure stage=$stage" >&2' ERR
vm "$old" <<'GUARD'
set -eu
[[ $(hostname -f) == bd001.field.test && -e /etc/bigtop-kdc/complete ]]
[[ $(docker inspect -f '{{index .Config.Labels "bigtop.field"}}' bigtop-field-db) == "$(cat /srv/bigtop-foundation/site.id)" ]]
[[ $(docker inspect -f '{{.State.Running}}' bigtop-field-db) == true ]]
GUARD
docker load -i kit/runtimes/postgres15-image.tar.gz >/dev/null
[[ $(primary 'SELECT pg_is_in_recovery()') == f ]]
for i in {1..20}; do
  connected=$(primary "SELECT count(DISTINCT datname) FROM pg_stat_activity WHERE datname IN ('ambari','hive','ranger')")
  [[ $connected == 3 ]] && break
  sleep 2
done
[[ $connected == 3 ]]
echo "LIVE_DB original_databases_connected=$connected"
[[ $(primary "SELECT count(*) FROM pg_stat_replication") == 0 ]]
stage=replica
export PGPASSWORD
PGPASSWORD=$(cat /proc/sys/kernel/random/uuid)
primary "CREATE ROLE field_repl LOGIN REPLICATION PASSWORD '$PGPASSWORD';"
vm "$old" <<'HBA'
set -eu
echo "hostssl replication field_repl 192.168.199.1/32 scram-sha-256" >> /srv/bigtop-foundation/db-private/hba.conf
HBA
[[ $(primary "SELECT pg_reload_conf()") == t ]]
[[ $(primary "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL") == 0 ]]
# Private test certificate and server key go directly from the VM into the
# ephemeral DB container. Never write them to runner files, logs or artifacts.
docker run -d --network host --user postgres --name "$pg" --label "field.live=$GITHUB_RUN_ID" \
  -e PGPASSWORD --entrypoint sh offline/postgres:15 -ec '
    while ! test -f /tmp/ready; do sleep 1; done
    export PGDATA=/tmp/standby
    pg_basebackup -w -c fast -R -D "$PGDATA" -X stream -d "host=$1 hostaddr=$2 port=5432 sslmode=verify-full sslrootcert=/tmp/conf/tls.crt user=field_repl"
    exec postgres -D "$PGDATA" -c listen_addresses="$3" -c port=5432 -c ssl=on \
      -c ssl_key_file=/tmp/conf/tls.key -c ssl_cert_file=/tmp/conf/tls.crt -c hba_file=/tmp/conf/hba.conf
  ' _ "$name" "$old" "$new" >/dev/null
unset PGPASSWORD
printf '%s\n' 'set -eu' 'cd /srv/bigtop-foundation/db-private' 'tar cf - tls.crt tls.key hba.conf' |
  vm "$old" |
  docker exec -i "$pg" sh -ec 'umask 077; mkdir /tmp/conf; cd /tmp/conf; tar xf - --no-same-owner; chmod 600 tls.key; touch /tmp/ready'
stage=streaming
for i in {1..120}; do
  if [[ $(replica 'SELECT pg_is_in_recovery()' 2>/dev/null) == t ]]; then break; fi
  if [[ $(docker inspect -f '{{.State.Running}}' "$pg") != true ]]; then
    docker logs "$pg" 2>&1 | grep -Ei 'fatal|error|failed' | grep -Eiv 'password|secret|token|key|credential' | tail -6 || true
    exit 1
  fi
  sleep 2
done
[[ $(replica 'SELECT pg_is_in_recovery()') == t ]]
[[ $(primary 'SELECT system_identifier FROM pg_control_system()') == "$(replica 'SELECT system_identifier FROM pg_control_system()')" ]]
primary "ALTER SYSTEM SET synchronous_standby_names='*';"
[[ $(primary 'SELECT pg_reload_conf()') == t ]]
check="SELECT count(*) FROM pg_stat_replication r JOIN pg_stat_ssl s USING (pid) WHERE r.usename='field_repl' AND r.state='streaming' AND r.sync_state='sync' AND s.ssl"
for i in {1..45}; do
  [[ $(primary "$check") == 1 ]] && break
  sleep 2
done
[[ $(primary "$check") == 1 ]]
primary "SET synchronous_commit='remote_apply'; CREATE TABLE public.live_probe AS SELECT generate_series(1,1000) AS id;"
[[ $(replica 'SELECT count(*) FROM public.live_probe') == 1000 ]]
lsn=$(primary 'SELECT pg_current_wal_flush_lsn()')
[[ $lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]]
for i in {1..30}; do
  [[ $(replica "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn") == t ]] && break
  sleep 1
done
[[ $(replica "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn") == t ]]
echo 'LIVE_DB synchronous_streaming tls=yes replayed=1000'
stage=stop-primary
start=$SECONDS
vm "$old" <<'STOP'
set -eu
docker update --restart=no bigtop-field-db >/dev/null
docker stop -t 60 bigtop-field-db >/dev/null
[[ $(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' bigtop-field-db) == 'false 0' ]]
STOP
echo 'LIVE_DB primary_stopped restart_disabled=yes'
stage=promote
[[ $(replica 'SELECT pg_promote(true,60)') == t ]]
[[ $(replica 'SELECT pg_is_in_recovery()') == f ]]
replica 'INSERT INTO public.live_probe VALUES (1001)'
[[ $(replica 'SELECT count(*) FROM public.live_probe') == 1001 ]]
echo "LIVE_DB promoted write_check_s=$((SECONDS-start))"
stage=redirect
for i in 1 2 3; do
  vm "192.168.199.1$i" <<'UPDATE'
set -euo pipefail
name=pg-writer.prod.example.internal
[[ $(getent ahostsv4 "$name" | awk '{print $1}' | sort -u) == 192.168.199.11 ]]
sed -i -E 's/^192\.168\.199\.11([[:space:]]+pg-writer\.prod\.example\.internal[[:space:]]*)$/192.168.199.1\1/' /etc/hosts
[[ $(getent ahostsv4 "$name" | awk '{print $1}' | sort -u) == 192.168.199.1 ]]
UPDATE
done
echo "LIVE_DB endpoint_updated nodes=3 elapsed_s=$((SECONDS-start))"
