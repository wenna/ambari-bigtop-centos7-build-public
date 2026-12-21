#!/usr/bin/env bash
# 普通管理员在控制机执行，仅用于 Ambari 已启动、尚未建集群的新装环境。
set -euo pipefail
(( EUID > 0 ))
site=$(realpath "${1:?请指定现场配置目录}")
source "$site/site.env"
[[ $BOOTSTRAP_USER != root && $API_NETRC == /etc/bigtop-deploy/ambari.netrc ]]
ssh -p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE" \
  "$BOOTSTRAP_USER@$AMBARI_FQDN" 'sudo -n /bin/bash -s' <<'SERVER'
set -euo pipefail
umask 077
exec 9>/var/lib/bigtop-deploy/ambari/audit.lock
flock -n 9
api=(curl -fsS --noproxy '*' --max-time 15 --netrc-file /etc/bigtop-deploy/ambari.netrc)
empty_cluster() {
  "${api[@]}" http://localhost:8080/api/v1/clusters |
    python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["items"] == [] else "Existing cluster: refusing to modify the stack")'
}
empty_cluster
cd /var/lib/ambari-server/resources/stacks/BIGTOP/3.2.0/services
file=HDFS/kerberos.json
[[ -f $file && ! -L $file ]]
tmp=$(mktemp HDFS/.kerberos.XXXXXXXX)
trap 'rm -f -- "$tmp"' EXIT
cp --preserve=all "$file" "$tmp"
python3 - "$tmp" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
doc = json.loads(path.read_text())
hdfs, = [s for s in doc["services"] if s["name"] == "HDFS"]
nn, = [c for c in hdfs["components"] if c["name"] == "NAMENODE"]
source, = [i for i in nn["identities"] if i["name"] == "namenode_nn"]
if source["keytab"]["configuration"] != "hdfs-site/dfs.namenode.keytab.file":
    sys.exit("Unexpected NameNode keytab mapping")
yarn, = [s for s in json.loads(pathlib.Path("YARN/kerberos.json").read_text())["services"] if s["name"] == "YARN"]
config, = [c["ranger-yarn-audit"] for c in yarn["configurations"] if "ranger-yarn-audit" in c]
prefix = "xasecure.audit.jaas.Client."
keys = [prefix + k for k in ("loginModuleName", "loginModuleControlFlag", "option.useKeyTab",
                             "option.storeKey", "option.serviceName")]
keys.append("xasecure.audit.destination.solr.force.use.inmemory.jaas.config")
settings = {"ranger-hdfs-audit": {k: config[k] for k in keys}}
identity = {"name": "hdfs_namenode_audit_nn", "reference": "/HDFS/NAMENODE/namenode_nn",
            "principal": {"configuration": "ranger-hdfs-audit/" + prefix + "option.principal"},
            "keytab": {"configuration": "ranger-hdfs-audit/" + prefix + "option.keyTab"}}
if (identity in nn["identities"] and settings in hdfs["configurations"]
        and json.dumps(hdfs).count("ranger-hdfs-audit") == 3
        and sum(i["name"] == identity["name"] for i in nn["identities"]) == 1):
    print("JAAS mapping already present")
    sys.exit(0)
if "ranger-hdfs-audit" in json.dumps(hdfs) or any(i["name"] == identity["name"] for i in nn["identities"]):
    sys.exit("Existing Ranger HDFS audit mapping differs, refusing to overwrite")
nn["identities"].append(identity)
hdfs["configurations"].append(settings)
path.write_text(json.dumps(doc, indent=2) + "\n")
PY
if ! cmp -s "$file" "$tmp"; then
  backup=/var/lib/bigtop-deploy/ambari/hdfs-kerberos.$(sha256sum "$file" | cut -d' ' -f1).json
  if [[ ! -e $backup ]]; then cp --preserve=all "$file" "$backup"; fi
  cmp -s "$file" "$backup"
  mv -fT "$tmp" "$file"
  ready() {
    (umask 022; ambari-server restart </dev/null) || return 1
    for i in {1..60}; do
      if "${api[@]}" http://localhost:8080/api/v1/hosts 2>/dev/null |
          python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["items"] else 1)' 2>/dev/null; then return 0; fi
      sleep 3
    done
    return 1
  }
  if ! ready; then
    cp --preserve=all "$backup" "$file"
    echo "已恢复原配置，检查 Ambari Server 日志" >&2
    ready || true
    exit 1
  fi
fi
echo 'HDFS Ranger Kerberos audit mapping ready'
SERVER
