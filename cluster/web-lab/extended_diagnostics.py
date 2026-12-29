"""Collect failed Ambari task identities and relevant daemon errors from the field lab."""
import csv
import json
import os
import re
from pathlib import Path
import subprocess


def collect(page):
    site = Path(os.environ["FIELD_SITE"])
    cluster = json.loads((site / "web-install.json").read_text())["cluster_name"]
    api = f"http://{os.environ['AMBARI_IP']}:8080/api/v1/clusters/{cluster}"
    requests = page.request.get(api + "/requests?fields=Requests/id,Requests/request_status")
    if requests.ok:
        for item in requests.json()["items"]:
            request_id = int(item["Requests"]["id"])
            tasks = page.request.get(api + f"/requests/{request_id}/tasks",
                                     params={"fields": "Tasks/id,Tasks/role,Tasks/status,Tasks/command,Tasks/host_name"})
            if tasks.ok:
                for row in tasks.json()["items"]:
                    task = row["Tasks"]
                    if task["status"] != "COMPLETED":
                        print("Ambari task", request_id, *(task.get(k) for k in
                              ("id", "role", "command", "host_name", "status")), flush=True)
                    if task["status"] in {"FAILED", "TIMEDOUT", "HOLDING_FAILED"}:
                        detail = page.request.get(api + f"/requests/{request_id}/tasks/{task['id']}",
                                                  params={"fields": "Tasks/stderr,Tasks/stdout"})
                        if detail.ok:
                            details = detail.json()["Tasks"]
                            for name in ("stderr", "stdout"):
                                lines = [line[:700] for line in (details.get(name) or "").splitlines()
                                         if re.search(r'error|exception|denied|no such|not found|caused by|fatal|^\s+File "[^"]+\.py", line', line, re.I)
                                         and not re.search(r"password|secret|passphrase|token|credential|authorization|PG!|R9!", line, re.I)]
                                for line in dict.fromkeys(lines[:10] + lines[-10:]):
                                    print("Task", task["id"], name, line, flush=True)

    with (site / "nodes.csv").open() as stream:
        nodes = list(csv.DictReader(stream))
    for node in nodes:
        print("Extended daemon diagnostics", node["fqdn"], flush=True)
        subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o",
                        f"UserKnownHostsFile={site / 'known_hosts'}", "-i", str(site / "admin"),
                        "siteadmin@" + node["address"], "sudo -n /bin/bash -s"], text=True, timeout=60, input=r"""
ss -lnt | grep -E ':(50070|9870|8020|6080|8886)[[:space:]]' || true
rpm -qa | grep -E '^(ranger_|phoenix-|ambari-infra-solr)' | sort
if compgen -G '/var/log/hadoop/hdfs/*journalnode*.log' >/dev/null; then
  python3 - <<'PY'
import xml.etree.ElementTree as ET
for conf in ('core-site', 'hdfs-site'):
    for prop in ET.parse('/etc/hadoop/conf/' + conf + '.xml').findall('property'):
        key = prop.findtext('name', '')
        if key in ('dfs.nameservices', 'dfs.ha.namenodes.prodns', 'dfs.namenode.kerberos.principal',
                   'dfs.journalnode.kerberos.principal', 'dfs.journalnode.kerberos.internal.spnego.principal',
                   'dfs.web.authentication.kerberos.principal', 'hadoop.http.authentication.type',
                   'dfs.namenode.rpc-address.prodns.nn1', 'dfs.namenode.rpc-address.prodns.nn2'):
            print(key, prop.findtext('value'))
PY
  grep -E '^(namespaceID|clusterID)=' /hadoop/hdfs/journal/prodns/current/VERSION
fi
find /var/log -maxdepth 5 -type f \( -iname '*namenode*.log' -o -iname '*namenode*.out' -o -iname '*journalnode*.log' -o -iname '*zkfc*.log' -o -iname 'xa_portal.log' -o -iname 'solr.log' \) -print0 |
while IFS= read -r -d '' log; do
  echo "$log"
  grep -Ei 'fatal|error|exception|denied|no such|not found|caused by|non-NN/JN|invalid request file transfer|Authentication failed|Starting web server as' "$log" |
    grep -Eiv 'password|passphrase|secret|token|credential|authorization|PG!|R9!' | cut -c1-800 | awk 'NR<=30 {print} {tail[NR%30]=$0} END {for(i=NR-29;i<=NR;i++) if(i>30) print tail[i%30]}'
done
""")
