#!/usr/bin/env bash
# From the verified kit, as the ordinary operator on the dedicated control host.
set -euo pipefail
umask 077
(( EUID > 0 ))
s=$(realpath "${1:?site directory}")
mode=${2:?trust, infra or nodes}
kit=$(cd "$(dirname "$0")/.." && pwd)
set -a
source "$s/site.env"; source "$s/access.env"; source "$s/foundation.env"
set +a
[[ $SSH_PORT =~ ^[0-9]+$ && $BOOTSTRAP_USER =~ ^[a-z_][a-z0-9_-]*$ && $BOOTSTRAP_USER != root ]]
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 "$kit/ops/field-settings.py" "$s" "$tmp"
mapfile -t v < "$tmp/web"
webhost=${v[0]} webport=${v[1]} app=${v[2]} runtime=${v[3]} huser=${v[4]} hdb=${v[5]} hca=${v[6]}
nodes=$tmp/nodes
private=$s/private
opts=(-p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE")
if [[ $mode == trust ]]; then
  while read -r slot host ip server; do
    key="$s/host-keys/$slot.pub"
    ssh-keygen -lf "$key" >/dev/null
    read -r kind blob _ < "$key"
    [[ $kind == ssh-ed25519 && $blob =~ ^[a-zA-Z0-9+/]+=*$ ]]
    names="$host,$ip"
    if [[ $SSH_PORT != 22 ]]; then names="[$host]:$SSH_PORT,[$ip]:$SSH_PORT"; fi
    printf '%s %s %s\n' "$names" "$kind" "$blob"
  done < "$nodes" > "$tmp/known"
  if [[ -e $SSH_KNOWN_HOSTS ]]; then cmp "$tmp/known" "$SSH_KNOWN_HOSTS" || { echo "Review the existing host key file"; exit 1; }
  else install -m 0600 "$tmp/known" "$SSH_KNOWN_HOSTS"; fi
  while read -r slot host ip server; do
    if ! ssh -n "${opts[@]}" "$BOOTSTRAP_USER@$ip" true; then
      ssh-copy-id -p "$SSH_PORT" -i "$BOOTSTRAP_IDENTITY_FILE.pub" -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" "$BOOTSTRAP_USER@$ip" </dev/tty
    fi
    printf 'test "$EUID" = 0\n' | ssh "${opts[@]}" "$BOOTSTRAP_USER@$ip" 'test "$(id -u)" -gt 0 && sudo -n /bin/bash -s'
    echo "$host trusted"
  done < "$nodes"
  exit
fi
(cd "$kit"; printf '%s  SHA256SUMS\n' "$MANIFEST_SHA256" | sha256sum --status -c -; sha256sum --quiet -c SHA256SUMS)
if [[ $mode == infra ]]; then
  install -d -m 0700 "$private"
  if [[ ! -e $private/ambari.netrc ]]; then
    (set -C; printf 'machine localhost login admin password admin\n' > "$private/ambari.netrc")
  fi
  for f in admin ambari hive ranger; do
    if [[ ! -e $private/$f.password ]]; then printf 'PG!%s\n' "$(openssl rand -hex 32)" > "$private/$f.password"; fi
  done
  if [[ ! -e $private/tls.crt && ! -e $private/tls.key ]]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 365 -subj "/CN=$PG_HOST" \
      -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\n[ext]\nbasicConstraints=critical,CA:TRUE\nsubjectAltName=DNS:%s,DNS:%s\n' "$PG_HOST" "$webhost") -keyout "$private/tls.key" -out "$private/tls.crt"
  fi
  UPSTREAM_NTP=${UPSTREAM_NTP:-}
  { declare -p INFRA_IP CLUSTER_CIDR PG_HOST PG_PORT PG_USER PG_DATABASE TIME_NAME UPSTREAM_NTP MANIFEST_SHA256 kit nodes private webhost webport app runtime huser hdb
    cat "$kit/ops/field-infra.sh"; } | sudo -n /bin/bash -s
  echo "Infrastructure ready; credentials in $private"
  exit
fi
[[ $mode == nodes && -s $private/ambari.password && -s $private/tls.crt && -s $private/ambari.netrc ]]
while read -r slot host ip server; do
  remote="$BOOTSTRAP_USER@$ip"
  # A verified pre-mounted kit is also supported.
  if ! ssh -n "${opts[@]}" "$remote" "test -d $(printf '%q' "$KIT_ROOT")"; then
    stage=$(ssh -n "${opts[@]}" "$remote" 'mktemp -d /var/tmp/bigtop-kit.XXXXXXXX')
    [[ $stage =~ ^/var/tmp/bigtop-kit\.[a-zA-Z0-9]+$ ]]
    tar cf - -C "$kit" . | ssh "${opts[@]}" "$remote" "tar xf - -C $stage"
    { declare -p KIT_ROOT MANIFEST_SHA256 stage
      cat <<'INSTALL'
set -eu
[[ $KIT_ROOT =~ ^/srv/[a-zA-Z0-9_-]+$ && ! -e $KIT_ROOT ]]
dest=$(mktemp -d /srv/.bigtop-kit.XXXXXXXX)
trap 'rm -rf "$dest"' EXIT
cp -R --no-preserve=ownership "$stage/." "$dest/"
[[ -z $(find "$dest" ! -type f ! -type d -print -quit) ]]
chmod -R go-w,a+rX "$dest"
(cd "$dest"; printf '%s  SHA256SUMS\n' "$MANIFEST_SHA256" | sha256sum --status -c -; sha256sum --quiet -c SHA256SUMS)
mv -T "$dest" "$KIT_ROOT"
INSTALL
    } | ssh "${opts[@]}" "$remote" 'sudo -n /bin/bash -s'
    ssh -n "${opts[@]}" "$remote" "chmod -R u+rwX -- $stage && rm -rf -- $stage"
  fi
  {
    echo 'set -eu; umask 077'
    declare -p INFRA_IP PG_HOST TIME_NAME webhost webport app runtime PG_CA hca API_NETRC PG_PASSWORD_FILE KIT_ROOT MANIFEST_SHA256
    printf 'cert=%q\n' "$(base64 -w0 "$private/tls.crt")"
    cat <<'NODE'
cd "$KIT_ROOT"
printf '%s  SHA256SUMS\n' "$MANIFEST_SHA256" | sha256sum --status -c -
sha256sum --quiet -c SHA256SUMS
for name in "$PG_HOST" "$TIME_NAME" "$webhost"; do
  found=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
  if [[ -z $found ]]; then printf '%s %s\n' "$INFRA_IP" "$name" >> /etc/hosts; else [[ $found == "$INFRA_IP" ]]; fi
done
put() {
  local data=$1 file=$2 mode=$3 staged
  if [[ ! -d $(dirname "$file") ]]; then
    if [[ $mode == 0644 ]]; then install -d -m 0755 "$(dirname "$file")"; else install -d -m 0700 "$(dirname "$file")"; fi
  fi
  staged=$(mktemp "$(dirname "$file")/.field.XXXXXXXX")
  printf '%s' "$data" | base64 -d > "$staged"
  if [[ -e $file ]]; then cmp -s "$staged" "$file" || { rm -f "$staged"; echo "Review existing file $file"; return 1; }; fi
  chmod "$mode" "$staged"; mv -fT "$staged" "$file"
  if command -v restorecon >/dev/null; then restorecon "$file"; fi
}
put "$cert" "$PG_CA" 0644
put "$cert" "$hca" 0644
put "$cert" /etc/pki/ca-trust/source/anchors/bigtop-field.crt 0644
update-ca-trust extract
if [[ -d $KIT_ROOT/controller-repo ]]; then
  rpm --import "$KIT_ROOT"/controller-repo/keys/RPM-GPG-KEY-{CentOS-7,EPEL-7}
  conf=/etc/yum.repos.d/bigtop-kerberos.repo
  staged=$(mktemp)
  printf '[bigtop-kerberos]\nname=Signed EL7 MIT Kerberos clients\nbaseurl=file://%s/controller-repo/\ngpgcheck=1\nenabled=1\nexclude=docker*,containerd*,container-selinux,nginx*\n' "$KIT_ROOT" > "$staged"
  [[ ! -e $conf ]] || cmp "$conf" "$staged"
  install -m 0644 "$staged" "$conf"; rm -f "$staged"
fi
# Retired mirrorlists can make yum fail before it consults the two verified repos.
# Preserve edited enterprise configurations and all originals.
for conf in /etc/yum.repos.d/CentOS-*.repo; do
  [[ -f $conf ]] || continue
  grep -Eq '^mirrorlist=https?://mirrorlist\.centos\.org/' "$conf" || continue
  expected=$(rpm -q --dump centos-release | awk -v file="$conf" '$1==file {print $4}')
  case ${#expected} in 32) hash=md5sum;; 64) hash=sha256sum;; *) continue;; esac
  if [[ $("$hash" "$conf" | cut -d' ' -f1) == "$expected" ]]; then
    [[ ! -e $conf.bigtop-saved ]]
    mv -- "$conf" "$conf.bigtop-saved"
  else
    echo "Review enabled CentOS mirrorlists in locally modified $conf"
  fi
done
for path in "$app" "$runtime"; do curl -fsS "https://$webhost:$webport${path}repodata/repomd.xml" -o /dev/null; done
NODE
    if [[ $server == 1 ]]; then
      printf 'put %q "$PG_PASSWORD_FILE" 0600\n' "$(base64 -w0 "$private/ambari.password")"
      printf 'put %q "$API_NETRC" 0600\n' "$(base64 -w0 "$private/ambari.netrc")"
    fi
  } | ssh "${opts[@]}" "$remote" 'sudo -n /bin/bash -s'
  echo "$host kit, infrastructure names and both repositories verified"
done < "$nodes"
