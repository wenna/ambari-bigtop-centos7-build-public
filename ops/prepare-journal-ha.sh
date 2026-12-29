#!/usr/bin/env bash
# 仅在本候选版首次启用 HDFS HA，向导第 4 步前使用。参数是三个 JournalNode 的完整主机名。
set -euo pipefail
(( EUID > 0 && $# == 4 ))
site=$(realpath "$1")
shift
source "$site/site.env"
[[ $BOOTSTRAP_USER != root && $SSH_PORT =~ ^[0-9]+$ ]]
src=$(dirname "$(realpath "$0")")/hdfs-17276/JspHelper.java
[[ $(sha256sum "$src" | cut -d' ' -f1) == d747218fe1287f1add79ab59907005186a0f46c94c82b617f44b6af5109bed96 ]]
[[ $(printf '%s\n' "$@" | sort -u | wc -l) == 3 ]]
for host in "$@"; do
  [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]]
  awk -F, -v h="$host" 'NR>1 && $2==h {n++} END {exit n!=1}' "$site/hosts.csv"
done
for host in "$@"; do
  {
    printf 'source64=%s\n' "$(base64 -w0 "$src")"
    cat <<'NODE'
set -euo pipefail
umask 077
lib=/usr/bigtop/3.3.0/usr/lib
jdk=/usr/lib/jvm/java-1.8.0-openjdk/bin
target=$(realpath -e "$lib/hadoop-hdfs/hadoop-hdfs-3.3.6.jar" || realpath -e "$lib/hadoop-hdfs/hadoop-hdfs.jar")
[[ $target == "$lib/hadoop-hdfs/"* && $(stat -c %u "$target") == 0 ]]
rpm -qf "$target"
[[ $(rpm -qf --qf '%{VERSION}' "$target") == 3.3.6 ]]
if [[ -e /etc/security/keytabs/jn.service.keytab ]] || compgen -G '/hadoop/hdfs/journal/*/current/VERSION' >/dev/null ||
   pgrep -f '^.*org[.]apache[.]hadoop[.]hdfs[.]qjournal[.]server[.]JournalNode( |$)' >/dev/null; then
  echo 'JournalNode already configured or running, refusing online change' >&2
  exit 1
fi
backup=/var/lib/bigtop-deploy/hdfs-17276
install -d -m 700 "$backup"
exec 9>"$backup/lock"
flock -n 9
if [[ -f $backup/applied.sha256 ]]; then
  sha256sum -c "$backup/applied.sha256"
else
  work=$(mktemp -d)
  next=$(mktemp "$target.XXXXXXXX")
  trap 'rm -rf -- "$work"; rm -f -- "$next"' EXIT
  cd "$work"
  printf '%s' "$source64" | base64 -d > JspHelper.java
  [[ $(sha256sum JspHelper.java | cut -d' ' -f1) == d747218fe1287f1add79ab59907005186a0f46c94c82b617f44b6af5109bed96 ]]
  cp="$lib/hadoop/*:$lib/hadoop/lib/*:$lib/hadoop-hdfs/*:$lib/hadoop-hdfs/lib/*"
  "$jdk/javac" -proc:none -encoding UTF-8 -cp "$cp" -d . JspHelper.java
  class=org/apache/hadoop/hdfs/server/common/JspHelper.class
  [[ -f $class ]]
  "$jdk/jar" tf "$target" > entries
  grep -Fxq "$class" entries
  if grep -Eiq '^META-INF/[^/]+\.(SF|RSA|DSA|EC)$' entries; then exit 1; fi
  if [[ ! -e $backup/original.jar ]]; then cp --preserve=all "$target" "$backup/original.jar"; fi
  cmp "$target" "$backup/original.jar"
  cp --preserve=all "$target" "$next"
  "$jdk/jar" uf "$next" "$class"
  cp --attributes-only --preserve=all "$target" "$next"
  runuser -u hdfs -- test -r "$next"
  mkdir verify
  (cd verify && "$jdk/jar" xf "$next" "$class")
  cmp "$class" "verify/$class"
  mv -fT "$next" "$target"
  sha256sum "$target" "$backup/original.jar" > "$backup/applied.sha256"
fi
echo "HDFS-17276 ready $(hostname -f)"
NODE
  } | ssh -p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
      -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE" \
      "$BOOTSTRAP_USER@$host" 'sudo -n /bin/bash -s'
done
