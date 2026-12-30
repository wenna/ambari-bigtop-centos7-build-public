#!/usr/bin/env bash
# 仅限已启用 Kerberos、第一次执行 Ambari NameNode HA 向导的新集群。
# 普通管理员在控制机按页面逐次执行。禁止用于重建现有 HA 或强制覆盖。
set -euo pipefail
(( EUID > 0 && $# == 5 ))
site=$(realpath "$1")
action=$2
first=$3
second=$4
ns=$5
source "$site/site.env"
[[ $BOOTSTRAP_USER != root && $SSH_PORT =~ ^[0-9]+$ ]]
[[ $first != "$second" && $ns =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]]
for node in "$first" "$second"; do
  [[ $node =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]]
  awk -F, -v h="$node" 'NR>1 && $2==h {n++} END {exit n!=1}' "$site/hosts.csv"
done
case "$action" in
  4|6|8a) host=$first ;;
  8b) host=$second ;;
  *) echo '步骤只能为 4、6、8a、8b' >&2; exit 1 ;;
esac
printf '请核对向导步骤 %s，目标 %s，命名空间 %s。确认新建且已备份，输入 %s 继续：' "$action" "$host" "$ns" "$host"
read -r confirmation
[[ $confirmation == "$host" ]]
{
  declare -p first second host ns action
  cat <<'ADMIN'
set -eu
[[ $(hostname -f) == "$host" ]]
exec runuser -u hdfs -- /bin/bash -s -- "$first" "$second" "$ns" "$action" <<'HDFS'
set -euo pipefail
umask 077
cd /tmp
export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk HADOOP_CONF_DIR=/etc/hadoop/conf
export PATH="$PATH:/usr/bigtop/3.3.0/usr/lib/hadoop-hdfs/bin:/usr/bigtop/3.3.0/usr/lib/hadoop/bin"
cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
export KRB5CCNAME=FILE:$cache/ticket
kt=/etc/security/keytabs/hdfs.headless.keytab
principal=$(klist -kt "$kt" | awk '/@/ && !p {p=$NF} END {print p}')
test -n "$principal"
kinit -kt "$kt" "$principal"
klist -s
[[ $(hdfs getconf -confKey hadoop.security.authentication) == kerberos ]]
fs=$(hdfs getconf -confKey fs.defaultFS)
if [[ $4 == 4 ]]; then
  [[ $fs == "hdfs://$1:"* ]]
  hdfs dfsadmin -safemode enter
  hdfs dfsadmin -saveNamespace
else
  [[ ${fs%/} == "hdfs://$3" ]]
  [[ $(hdfs getconf -confKey "dfs.namenode.rpc-address.$3.nn1") == "$1:"* ]]
  [[ $(hdfs getconf -confKey "dfs.namenode.rpc-address.$3.nn2") == "$2:"* ]]
  case "$4" in
    6) hdfs namenode -initializeSharedEdits -nonInteractive </dev/null ;;
    8a) hdfs zkfc -formatZK -nonInteractive </dev/null ;;
    8b) hdfs namenode -bootstrapStandby -nonInteractive </dev/null ;;
  esac
fi
HDFS
ADMIN
} | ssh -p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE" \
    "$BOOTSTRAP_USER@$host" 'sudo -n /bin/bash -s'
echo "完成 $action $host，请核对页面状态"
