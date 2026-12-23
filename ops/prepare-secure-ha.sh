#!/usr/bin/env bash
# 在新装 Ambari 后、建集群前运行。仅适用于本候选版本及内置 Ranger。
set -euo pipefail
(( EUID > 0 ))
site=$(realpath "${1:?请指定现场配置目录}")
source "$site/site.env"
[[ $BOOTSTRAP_USER != root && $SSH_PORT =~ ^[0-9]+$ ]]
opts=(-p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes
      -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE")
ssh "${opts[@]}" "$BOOTSTRAP_USER@$AMBARI_FQDN" 'sudo -n /bin/bash -s' <<'SERVER'
set -euo pipefail
curl -fsS --noproxy '*' --max-time 15 --netrc-file /etc/bigtop-deploy/ambari.netrc http://localhost:8080/api/v1/clusters |
  python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["items"] == [] else "Existing cluster: refusing agent changes")'
SERVER
mapfile -t hosts < <(awk -F, 'NR>1 {print $2}' "$site/hosts.csv")
(( ${#hosts[@]} > 0 ))
for host in "${hosts[@]}"; do
  [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]]
  ssh "${opts[@]}" "$BOOTSTRAP_USER@$host" 'sudo -n /bin/bash -s' <<'AGENT'
set -euo pipefail
umask 077
file=/usr/lib/ambari-agent/lib/resource_management/libraries/functions/ranger_functions_v2.py
rpm -q ambari-agent
[[ $(rpm -q --qf '%{VERSION}-%{RELEASE}' ambari-agent) == 3.0.0.0-2.compat2.el7 ]]
if [[ ! -f $file ]]; then
  rpm -ql ambari-agent | grep 'ranger_functions_v2.py' || true
  exit 1
fi
[[ -f $file && ! -L $file && $(stat -c %u "$file") == 0 ]]
tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cp --preserve=all "$file" "$tmp"
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
src = p.read_text(encoding="utf-8")
old = "      admin_password = unicode(admin_password)"
new = '''      admin_password = str(admin_password)
      # EL7 HA: a second master reuses the already provisioned Ranger service.
      if component in ("hdfs", "yarn"):
        repo = self.get_repository_by_name_urllib2(
          repo_name, component, "true", str(ambari_ranger_admin) + ":" + str(ambari_ranger_password)
        )
        if not repo or repo.get("type") != component or repo.get("name") != repo_name or not repo.get("isEnabled"):
          raise Fail("Expected an existing enabled Ranger service for HA: " + repo_name)
        Logger.info("Verified existing Ranger service for HA: " + repo_name)
        return'''
if src.count(new) == 1 and old not in src:
    sys.exit(0)
if src.count(old) != 1 or new in src:
    sys.exit("Unexpected Ambari agent Ranger source")
src = src.replace(old, new)
compile(src, str(p), "exec")
p.write_text(src, encoding="utf-8")
PY
if ! cmp -s "$file" "$tmp"; then
  backup=/var/lib/bigtop-deploy/agent-ha
  install -d -m 0700 "$backup"
  if [[ ! -e $backup/ranger_functions_v2.py ]]; then
    cp --preserve=all "$file" "$backup/ranger_functions_v2.py"
  fi
  cmp "$file" "$backup/ranger_functions_v2.py"
  mv -fT "$tmp" "$file"
fi
echo "HA agent ready $(hostname -f)"
AGENT
done
