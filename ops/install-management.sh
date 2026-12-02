#!/usr/bin/env bash
# 普通管理员在控制机上执行。nodes.csv 仅用于 SSH 和 Agent 注册。
set -euo pipefail
umask 077
(( EUID > 0 ))
s=$(realpath "${1:?请指定现场配置目录}")
mode=${2:-install}
kit=$(cd "$(dirname "$0")/.." && pwd)
source "$s/management.env"
cd "$kit"
case "$mode" in install|kdc) ;; *) exit 64;; esac
(cd "$kit"; sha256sum -c "$s/kit-manifest.sha256"; sha256sum --quiet -c SHA256SUMS)
if [[ -f /etc/centos-release ]]; then
  { declare -p kit; cat <<'EL7'
set -eu
grep -Fxq 'CentOS Linux release 7.9.2009 (Core)' /etc/centos-release
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
rpm --import "$kit"/controller-repo/keys/*
for repo in controller-repo runtime-repo; do
  printf '[%s]\nname=%s\nbaseurl=file://%s/%s/\ngpgcheck=1\n' "$repo" "$repo" "$kit" "$repo"
done > "$dir/kit.repo"
yum -y --setopt="reposdir=$dir" install nginx chrony python3 openssh-clients openssl docker-ce policycoreutils-python krb5-server krb5-workstation
EL7
  } | sudo -n /bin/bash -s
fi
if [[ $mode == kdc ]]; then
  { declare -p KRB_REALM REPO_HOST; cat ops/new-kdc.sh; } | sudo -n /bin/bash -s
  (umask 077; printf 'cat /etc/bigtop-kdc/admin.password\n' | sudo -n /bin/bash -s > "$s/private/kdc-admin.password")
  exit
fi
python3 - "$s" "$AMBARI_FQDN" "$INFRA_IP" <<'PY'
import csv, ipaddress, re, sys
from pathlib import Path
s=Path(sys.argv[1])
with (s/'nodes.csv').open(encoding='utf-8-sig', newline='') as f:
    rows=csv.DictReader(f)
    if rows.fieldnames != ['fqdn','address']: sys.exit('nodes.csv 表头应为 fqdn,address')
    nodes=list(rows)
hosts=[r['fqdn'] for r in nodes]
ips=[str(ipaddress.IPv4Address(r['address'])) for r in nodes]
if hosts.count(sys.argv[2]) != 1 or len(set(ips))!=len(ips) or len(set(hosts))!=len(hosts):
    sys.exit('请检查 Server 主机名、重复主机名或 IP')
with (s/'hosts.csv').open('w',newline='') as f, (s/'bootstrap.csv').open('w',newline='') as g:
    a,b=csv.writer(f),csv.writer(g)
    a.writerow(['slot','fqdn','rack','roles']); b.writerow(['slot','address'])
    for i,(h,ip) in enumerate(zip(hosts,ips),1):
        slot='node'+str(i)
        a.writerow([slot,h,'default','ambari-server' if h==sys.argv[2] else 'ambari-agent'])
        b.writerow([slot,ip])
        key=s/'host-keys'/(h+'.pub')
        (s/'host-keys'/(slot+'.pub')).write_bytes(key.read_bytes())
(s/'relay-host').write_text(hosts[ips.index(sys.argv[3])] if sys.argv[3] in ips else '')
PY
{
  printf 'source %q\n' "$s/management.env"
  declare -p s
  cat <<'SITE'
AMBARI_ACCESS_MODE=managed
SSH_KNOWN_HOSTS=$s/known_hosts
PREPARE_OS=1
SET_HOSTNAME=1
MANAGE_ETC_HOSTS=1
BOOTSTRAP_INVENTORY=$s/bootstrap.csv
INVENTORY=$s/hosts.csv
KIT_ROOT=/srv/bigtop-kit
MANIFEST_SHA256=$(cut -d' ' -f1 "$s/kit-manifest.sha256")
RELAY_FQDN=$(cat "$s/relay-host")
NTP_SOURCES=$TIME_NAME
MAX_CLOCK_OFFSET_SECONDS=0.5
REQUIRED_MOUNTS=/
MIN_FREE_MIB=4096
PG_PORT=5432
PG_DATABASE=ambari
PG_USER=ambari
PG_CA=/etc/pki/bigtop/postgres-ca.crt
PG_PASSWORD_FILE=/etc/bigtop-deploy/ambari-db.password
API_NETRC=/etc/bigtop-deploy/ambari.netrc
API_BASE=http://localhost:8080
SITE
} > "$s/site.env"
printf 'GENERATE_DEPLOY_KEY=1\n' > "$s/access.env"
printf '# 继承 management.env 中的基础服务参数\n' > "$s/foundation.env"
# 首次没有管理员密钥时按 SSH 常规流程提示输入私钥口令。
mkdir -p -m 700 "$(dirname "$BOOTSTRAP_IDENTITY_FILE")"
[[ -f $BOOTSTRAP_IDENTITY_FILE ]] || ssh-keygen -t ed25519 -f "$BOOTSTRAP_IDENTITY_FILE"
for step in trust infra nodes; do bash ops/field-start.sh "$s" "$step"; done
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" plan
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" apply
bash ops/deploy-cluster.sh "$s/site.env" ambari
printf 'Ambari: http://%s:8080\n应用仓库: https://%s/bigtop/3.3.0/el7/x86_64/\nHive JDBC: jdbc:postgresql://%s:5432/hive?sslmode=verify-full&sslrootcert=/etc/pki/hive/pg-ca.crt\n' "$AMBARI_FQDN" "$REPO_HOST" "$PG_HOST"
