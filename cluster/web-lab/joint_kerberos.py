"""Read back the eleven-service field lab after the MIT KDC wizard."""
import json
import time


def get(page, url):
    response = page.request.get(url)
    if not response.ok:
        raise RuntimeError(f"Ambari GET {url}: {response.status}")
    return response.json()


def request_ids(page, api):
    return {int(r["Requests"]["id"]) for r in get(page, api + "/requests")["items"]}


def checks(page, api, rid):
    url = f"{api}/requests/{rid}/tasks?fields=Tasks/role,Tasks/command,Tasks/status"
    return [t["Tasks"]["role"] for t in get(page, url)["items"]
            if t["Tasks"]["command"] == "SERVICE_CHECK" and t["Tasks"]["status"] == "COMPLETED"]


def run_check(page, api, service, command):
    response = page.request.post(api + "/requests", headers={"X-Requested-By": "joint-lab"},
                                 data={"RequestInfo": {"context": "Kerberos check " + service, "command": command},
                                       "Requests/resource_filters": [{"service_name": service}]})
    if not response.ok:
        raise RuntimeError(f"{command}: HTTP {response.status}")
    rid = int(response.json()["Requests"]["id"])
    deadline = time.monotonic() + 600
    while time.monotonic() < deadline:
        status = get(page, f"{api}/requests/{rid}?fields=Requests/request_status")["Requests"]["request_status"]
        if status == "COMPLETED" and command in checks(page, api, rid):
            return
        if status not in {"PENDING", "QUEUED", "IN_PROGRESS"}:
            raise RuntimeError(f"{command}: request {rid} ended with {status} without a successful check")
        time.sleep(5)
    raise TimeoutError(command)


def verify(page, api, hosts, before, out):
    security = get(page, api + "?fields=Clusters/security_type")["Clusters"]["security_type"]
    services = sorted(s["ServiceInfo"]["service_name"] for s in get(page, api + "/services")["items"])
    fields = "HostRoles/state,HostRoles/desired_state,HostRoles/component_name,HostRoles/host_name"
    roles = [r["HostRoles"] for r in get(page, api + "/host_components?fields=" + fields)["items"]]
    print("Joint deployment", security, services, len(roles), flush=True)
    report = {"security": security, "services": services, "roles": roles}
    path = out / "joint-kerberos.json"
    path.write_text(json.dumps(report, indent=2))
    expected = {"ZOOKEEPER", "HDFS", "YARN", "MAPREDUCE2", "TEZ", "HIVE", "SPARK",
                "HBASE", "PHOENIX", "RANGER", "KERBEROS"}
    if security != "KERBEROS" or expected - set(services) or not {"AMBARI_INFRA_SOLR", "INFRA_SOLR"}.intersection(services):
        raise RuntimeError("Incomplete secured deployment")
    required = {"NAMENODE", "DATANODE", "RESOURCEMANAGER", "NODEMANAGER", "HISTORYSERVER",
                "ZOOKEEPER_SERVER", "HIVE_METASTORE", "HIVE_SERVER", "SPARK_JOBHISTORYSERVER",
                "HBASE_MASTER", "HBASE_REGIONSERVER", "RANGER_ADMIN", "INFRA_SOLR"}
    running = {r["component_name"] for r in roles if r["state"] == "STARTED"}
    bad = [r for r in roles if r["state"] != r["desired_state"] or r["state"] not in {"STARTED", "INSTALLED"}
           or (r["component_name"] in required and r["state"] != "STARTED")]
    if bad or required - running:
        raise RuntimeError(f"Incomplete daemons {required - running} or mismatched components {bad}")
    for role in ("DATANODE", "NODEMANAGER", "ZOOKEEPER_SERVER", "KERBEROS_CLIENT", "PHOENIX_CLIENT", "TEZ_CLIENT"):
        if {r["host_name"] for r in roles if r["component_name"] == role} != set(hosts):
            raise RuntimeError("Missing host coverage for " + role)
    done = set()
    for rid in sorted(request_ids(page, api) - before):
        done.update(checks(page, api, rid))
    print("Wizard service checks", sorted(done), flush=True)
    errors = []
    for service in ("ZOOKEEPER", "HDFS", "YARN", "MAPREDUCE2", "TEZ", "HIVE", "SPARK", "HBASE", "RANGER", "AMBARI_INFRA_SOLR"):
        command = "ZOOKEEPER_QUORUM_SERVICE_CHECK" if service == "ZOOKEEPER" else service + "_SERVICE_CHECK"
        if command in done:
            continue
        try:
            run_check(page, api, service, command)
            done.add(command)
            print("Passed", command, flush=True)
        except RuntimeError as error:
            errors.append(str(error))
            print(error, flush=True)
    report["service_checks"] = sorted(done)
    path.write_text(json.dumps(report, indent=2))
    if errors:
        raise RuntimeError(errors)


if __name__ == "__main__":
    # Look up the unique principal used by verify-secure-hdfs, via Ranger's Solr-backed audit.
    import csv
    import os
    from pathlib import Path
    import re
    from urllib.parse import urlencode
    from verify_ranger_audit import api

    site = Path(os.environ["FIELD_SITE"])
    report = json.loads(Path("web-evidence/joint-kerberos.json").read_text())
    if report["security"] != "KERBEROS":
        raise RuntimeError("Not a secured lab")
    host = next(r["host_name"] for r in report["roles"] if r["component_name"] == "RANGER_ADMIN")
    with (site / "nodes.csv").open() as stream:
        ip = next(row["address"] for row in csv.DictReader(stream) if row["fqdn"] == host)
    log = (site / "hdfs-check.log").read_text()
    principal = re.search(r"Default principal: (fieldcheck-[0-9]+@\S+)", log).group(1)
    user = principal.split("@")[0]
    resource = re.search(r"Authenticated read verified: (/tmp/krb-audit-[a-f0-9-]{36})", log).group(1)
    auth = ("admin", (site / "private/lab-admin_password").read_text().strip())
    base = f"http://{ip}:6080/service/assets/accessAudit"
    query = urlencode({"resourcePath": resource})
    keys = ("requestUser", "resourcePath", "accessType", "action", "accessResult", "repoName", "eventId", "eventTime")
    for attempt in range(36):
        events = api(base + "?" + query, auth)["vXAccessAudits"]
        event = next((e for e in events if e.get("requestUser") in (user, principal)
                      and e.get("resourcePath") == resource and e.get("action") == "read"
                      and e.get("accessType") == "open" and e.get("accessResult") == 1
                      and e.get("eventId") and e.get("repoName") == "prod_hadoop"), None)
        if event:
            evidence = {k: event[k] for k in keys}
            Path("web-evidence/joint-audit.json").write_text(json.dumps(evidence, indent=2))
            print("Authenticated HDFS audit", evidence)
            break
        time.sleep(5)
    else:
        print("Resource events", [{k: e.get(k) for k in keys} for e in events[:8]])
        recent = api(base + "?pageSize=100", auth)["vXAccessAudits"]
        print("Latest events", [{k: e.get(k) for k in keys} for e in recent[:5]])
        raise RuntimeError("Ranger did not return the authenticated file read")
