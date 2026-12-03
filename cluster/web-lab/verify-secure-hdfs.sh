#!/usr/bin/env bash
# Run only inside the disposable field-acceptance VM that hosts the KDC and Ambari.
set -euo pipefail
umask 077
api=http://localhost:8080/api/v1/clusters/prod
client=(curl -fsS --globoff --netrc-file /etc/bigtop-deploy/ambari.netrc)
"${client[@]}" "$api?fields=Clusters/security_type" | python3 -c 'import json,sys; v=json.load(sys.stdin)["Clusters"]["security_type"]; print("Cluster security:",v); sys.exit(v!="KERBEROS")'
"${client[@]}" "$api/host_components?fields=HostRoles/state,HostRoles/desired_state" | python3 -c '
import json,sys
roles=[r["HostRoles"] for r in json.load(sys.stdin)["items"]]
required={"NAMENODE","DATANODE","RESOURCEMANAGER","NODEMANAGER","ZOOKEEPER_SERVER","HIVE_SERVER"}
started={r["component_name"] for r in roles if r["state"]=="STARTED"}
bad=[(r["host_name"],r["component_name"],r["state"],r["desired_state"]) for r in roles if r["state"] != r["desired_state"] or (r["component_name"] in required and r["state"]!="STARTED")]
print("Host components:",len(roles),"mismatches:",bad)
sys.exit(not required.issubset(started) or bool(bad))'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export KRB5CCNAME=FILE:$tmp/ticket
export KRB5_CONFIG=/etc/bigtop-kdc/client.conf
hdfs=$(command -v hdfs || find /usr/bigtop -path '*/bin/hdfs' -type f -print -quit)
test -x "$hdfs"
test "$("$hdfs" getconf -confKey hadoop.security.authentication)" = kerberos
if "$hdfs" dfs -ls / > "$tmp/no-ticket" 2>&1; then
  echo 'HDFS unexpectedly accepted a client without a ticket'
  exit 1
fi
grep -Eiq 'kerberos|GSS|SASL|credential|Failed to find any Kerberos tgt' "$tmp/no-ticket"
realm=$(awk '/default_realm/{print $3}' "$KRB5_CONFIG")
principal="fieldcheck-$RANDOM@$realm"
kadmin.local -r "$realm" -q "addprinc -randkey $principal"
kadmin.local -r "$realm" -q "ktadd -k $tmp/client.keytab $principal"
kinit -kt "$tmp/client.keytab" "$principal"
klist
"$hdfs" dfs -ls / > "$tmp/with-ticket"
echo "HDFS accepted the authenticated read after rejecting the ticketless client."
