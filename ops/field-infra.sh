# Executed by field-start.sh on the dedicated Ubuntu infrastructure host.
set -euo pipefail
umask 077
. /etc/os-release
[[ $(uname -m) == x86_64 ]]
ip -o -4 addr show | awk -v ip="$INFRA_IP" '{split($4,a,"/"); if(a[1]==ip) ok=1} END{exit !ok}'
exec 9>/run/lock/bigtop-foundation
flock -n 9
if [[ $ID == centos ]]; then
  grep -Fxq 'CentOS Linux release 7.9.2009 (Core)' /etc/centos-release
  unit=chronyd
elif [[ $ID == ubuntu && $VERSION_ID == 24.04 ]]; then
  export DEBIAN_FRONTEND=noninteractive
  packages=(nginx chrony)
  command -v docker >/dev/null || packages+=(docker.io)
  apt-get -q update
  apt-get -qy install "${packages[@]}"
  unit=chrony
else
  echo "Unsupported control host" >&2; exit 1
fi
systemctl enable --now docker
root=/srv/bigtop-foundation
install -d -m 0755 "$root"
identity=$(printf '%s\n' "$INFRA_IP" "$CLUSTER_CIDR" "$PG_HOST" "$PG_PORT" "$PG_USER" "$PG_DATABASE" "$huser" "$hdb" "$webhost" "$webport" "$app" "$runtime" "$TIME_NAME" | sha256sum)
if [[ -f $root/site.id ]]; then
  [[ $(cat "$root/site.id") == "$identity" ]] || { echo "Existing infrastructure configuration differs" >&2; exit 1; }
else
  [[ -z $(ls -A "$root") ]] && ! docker container inspect bigtop-field-db >/dev/null 2>&1 || { echo "Existing unmanaged deployment" >&2; exit 1; }
  printf '%s\n' "$identity" > "$root/site.id"
fi
install -d -m 0700 "$root/db-private"
install -d -m 0755 "$root/repo"
for f in admin.password ambari.password hive.password tls.key tls.crt; do
  if [[ -e $root/db-private/$f ]]; then cmp -s "$root/db-private/$f" "$private/$f" || { echo "Credential changed: $f" >&2; exit 1; }
  else install -m 0600 "$private/$f" "$root/db-private/$f"; fi
done
# Only the two yum repositories are served by nginx.
if [[ ! -d $root/repo/$MANIFEST_SHA256 ]]; then
  stage=$(mktemp -d "$root/repo/.stage.XXXXXX")
  cp -R "$kit/yum-staging" "$kit/runtime-repo" "$stage/"
  (cd "$stage"; awk '$2 ~ /^\.\/(yum-staging|runtime-repo)\//' "$kit/SHA256SUMS" | sha256sum --quiet -c -)
  chmod -R a+rX "$stage"
  chmod 0755 "$stage"
  mv -T "$stage" "$root/repo/$MANIFEST_SHA256"
fi
dns_record() {
  local ip=$1 name=$2 found
  found=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u) || true
  if [[ $ip == "$INFRA_IP" && $name == "$(hostname)" && $found != "$ip" ]]; then
    # nss-myhostname synthesizes all interface addresses, including docker0, on a fresh host.
    local configured
    configured=$(getent -s files ahostsv4 "$name" | awk '{print $1}' | sort -u) || true
    [[ -z $configured ]] || { echo "Conflicting hosts entry: $name" >&2; return 1; }
    configured=$(getent -s dns ahostsv4 "$name" | awk '{print $1}' | sort -u) || true
    [[ -z $configured || $configured == "$ip" ]] || { echo "Conflicting DNS: $name" >&2; return 1; }
    found=
  fi
  if [[ -z $found ]]; then printf '%s %s\n' "$ip" "$name" >> /etc/hosts
  elif [[ $found != "$ip" ]]; then echo "Conflicting DNS: $name $found" >&2; return 1; fi
}
while read -r slot host ip server; do dns_record "$ip" "$host"; done < "$nodes"
for name in "$PG_HOST" "$webhost" "$TIME_NAME"; do dns_record "$INFRA_IP" "$name"; done
if [[ $ID == centos ]]; then
  [[ $UPSTREAM_NTP =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]
  if getent ahostsv4 "$UPSTREAM_NTP" | awk -v ip="$INFRA_IP" '$1==ip{f=1} END{exit !f}'; then echo '上游时钟不能指向控制机自身'; exit 1; fi
  staged=$(mktemp)
  /usr/bin/python "$kit/ops/prepare-config.py" chrony /etc/chrony.conf "$staged" "$UPSTREAM_NTP"
  grep -Fxq "allow $CLUSTER_CIDR" "$staged" || printf 'allow %s\n' "$CLUSTER_CIDR" >> "$staged"
  [[ -f $root/chrony.original ]] || cp -p /etc/chrony.conf "$root/chrony.original"
  cat "$staged" > /etc/chrony.conf
  rm -f "$staged"
else
  printf 'allow %s\n' "$CLUSTER_CIDR" > /etc/chrony/conf.d/bigtop-field.conf
  if [[ -n $UPSTREAM_NTP ]]; then
    [[ $UPSTREAM_NTP =~ ^[A-Za-z0-9][A-Za-z0-9.:-]+$ ]]
    printf 'server %s iburst prefer\n' "$UPSTREAM_NTP" >> /etc/chrony/conf.d/bigtop-field.conf
  fi
fi
systemctl enable "$unit"
systemctl restart "$unit"
chronyc waitsync 30 0.5 0 2 || { chronyc sources -v; echo "Configure a reachable upstream NTP source on the control host"; exit 1; }
chronyc sources -v
docker load -i "$kit/runtimes/postgres15-image.tar.gz"
pguid=$(docker run --rm --network none offline/postgres:15 id -u postgres)
chown "$pguid" "$root/db-private/"{tls.key,tls.crt,admin.password}
printf 'local all all trust\nhostssl all all %s scram-sha-256\n' "$CLUSTER_CIDR" > "$root/db-private/hba.conf"
chmod 0644 "$root/db-private/hba.conf"
if ! docker container inspect bigtop-field-db >/dev/null 2>&1; then
  docker run -d --name bigtop-field-db --label "bigtop.field=$identity" --restart unless-stopped --network host \
    -v "$root/pgdata:/var/lib/postgresql/data" \
    -v "$root/db-private/tls.key:/run/pg.key:ro" -v "$root/db-private/tls.crt:/run/pg.crt:ro" \
    -v "$root/db-private/hba.conf:/run/hba.conf:ro" -v "$root/db-private/admin.password:/run/db-password:ro" \
    -e POSTGRES_PASSWORD_FILE=/run/db-password offline/postgres:15 \
    -c "listen_addresses=$INFRA_IP" -p "$PG_PORT" -c ssl=on -c ssl_cert_file=/run/pg.crt -c ssl_key_file=/run/pg.key -c hba_file=/run/hba.conf
else
  [[ $(docker inspect -f '{{index .Config.Labels "bigtop.field"}}' bigtop-field-db) == "$identity" ]]
  docker start bigtop-field-db >/dev/null
fi
psql=(docker exec -i bigtop-field-db psql -X -qAt -v ON_ERROR_STOP=1 -p "$PG_PORT" -U postgres -d postgres)
for i in {1..60}; do
  if docker exec bigtop-field-db sh -ec 'test "$(cat /proc/1/comm)" = postgres && pg_isready -p "$1"' _ "$PG_PORT" >/dev/null 2>&1; then break; fi
  sleep 2
done
pairs=("$PG_USER $PG_DATABASE ambari" "$huser $hdb hive")
if [[ -f $kit/manifests/security-rpms.sha256 ]]; then pairs+=("ranger ranger ranger"); fi
for pair in "${pairs[@]}"; do
  read -r user db file <<< "$pair"
  secret=$(cat "$private/$file.password")
  [[ $secret =~ ^PG![a-f0-9]{64}$ ]]
  if [[ $(printf "SELECT count(*) FROM pg_roles WHERE rolname='%s';" "$user" | "${psql[@]}") == 0 ]]; then
    printf "CREATE ROLE %s LOGIN PASSWORD '%s';\n" "$user" "$secret" | "${psql[@]}"
  fi
  owner=$(printf "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname='%s';" "$db" | "${psql[@]}")
  if [[ -z $owner ]]; then printf 'CREATE DATABASE %s OWNER %s;\n' "$db" "$user" | "${psql[@]}"; else [[ $owner == "$user" ]]; fi
  # Verify the real private TCP endpoint using the intended application identity.
  printf '%s\n' "$secret" | docker exec -i bigtop-field-db sh -ec 'read -r PGPASSWORD; export PGPASSWORD; exec psql -XAt "$1" -c "select current_user"' _ \
    "host=$PG_HOST hostaddr=$INFRA_IP port=$PG_PORT dbname=$db user=$user sslmode=verify-full sslrootcert=/run/pg.crt"
done
conf=/etc/nginx/conf.d/bigtop-field.conf
if [[ -e $conf ]]; then grep -Fxq '# Managed by bigtop field installer' "$conf" || exit 1; fi
cat > "$conf" <<EOF
# Managed by bigtop field installer
server {
  listen $INFRA_IP:$webport ssl;
  server_name $webhost;
  ssl_certificate $root/db-private/tls.crt;
  ssl_certificate_key $root/db-private/tls.key;
  allow $CLUSTER_CIDR;
  deny all;
  location $app { alias $root/repo/$MANIFEST_SHA256/yum-staging/; }
  location $runtime { alias $root/repo/$MANIFEST_SHA256/runtime-repo/; }
  location / { return 404; }
}
EOF
if [[ $ID == centos ]] && selinuxenabled; then
  for rule in "$root/repo(/.*)?" "$root/db-private/tls\.(crt|key)"; do
    semanage fcontext -l -C | grep -Fq "$rule " || semanage fcontext -a -t httpd_sys_content_t "$rule"
  done
  restorecon -R "$root/repo" "$root/db-private/tls.crt" "$root/db-private/tls.key"
fi
nginx -t
systemctl enable --now nginx
systemctl reload nginx
