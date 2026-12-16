"""Verify a real, policy-authorized HDFS read in Ranger and Solr on disposable EL7 VMs."""
import base64
import csv
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from urllib.parse import parse_qs, quote, urlencode, urlsplit
from urllib.request import Request, urlopen
import uuid

from playwright.sync_api import expect, sync_playwright


def api(url, credentials=None, method="GET", body=None):
    headers = {"Accept": "*/*" if "/api/v1/clusters/" in url else "application/json"}
    if credentials:
        token = base64.b64encode(":".join(credentials).encode()).decode()
        headers["Authorization"] = "Basic " + token
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    with urlopen(Request(url, data=data, headers=headers, method=method), timeout=30) as resp:
        result = resp.read()
        return json.loads(result) if result.strip() else None


def main():
    if os.environ.get("FIELD_PROFILE") != "extended":
        raise RuntimeError("Run only on the disposable extended acceptance cluster")
    site = Path(os.environ["FIELD_SITE"])
    ambari_ip = os.environ["AMBARI_IP"]
    cluster = json.loads((site / "web-install.json").read_text())["cluster_name"]
    with (site / "nodes.csv").open() as stream:
        addresses = {row["fqdn"]: row["address"] for row in csv.DictReader(stream)}
    if ambari_ip not in addresses.values():
        raise ValueError("Ambari host is outside the lab inventory")
    stack = f"http://{ambari_ip}:8080/api/v1/clusters/{quote(cluster, safe='')}"
    ambari_auth = ("admin", "admin")
    if api(stack + "?fields=Clusters/security_type", ambari_auth)["Clusters"]["security_type"] != "NONE":
        raise ValueError("This test requires the pre-Kerberos lab")
    rows = api(stack + "/host_components?fields=HostRoles/state", ambari_auth)["items"]

    def role_ip(name):
        for item in rows:
            role = item["HostRoles"]
            if role["component_name"] == name and role["state"] == "STARTED":
                return addresses[role["host_name"]]
        raise RuntimeError(f"No running {name} registered with Ambari")

    ranger = f"http://{role_ip('RANGER_ADMIN')}:6080"
    solr = f"http://{role_ip('INFRA_SOLR')}:8886/solr"
    auth = ("admin", (site / "private/lab-admin_password").read_text().strip())
    services = api(ranger + "/service/public/v2/api/service", auth)
    hdfs_services = [svc["name"] for svc in services if svc["type"] == "hdfs"]
    if len(hdfs_services) != 1:
        raise RuntimeError(f"Expected one lab HDFS Ranger service, found {len(hdfs_services)}")
    service = hdfs_services[0]
    token = uuid.uuid4().hex
    resource = "/tmp/ranger-field-" + token
    evidence = Path("web-evidence")
    evidence.mkdir(exist_ok=True)

    def ssh(command, privileged=False, check=True):
        args = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o",
                f"UserKnownHostsFile={site / 'known_hosts'}", "-i", str(site / "admin"),
                f"siteadmin@{ambari_ip}", "sudo -n /bin/bash -s" if privileged else "/bin/bash -s"]
        setup = """set -eu
hdfs=$(command -v hdfs || find /usr/bigtop -path '*/bin/hdfs' -type f -print -quit)
test -x "$hdfs"
"""
        return subprocess.run(args, input=setup + command, text=True, capture_output=True,
                              check=check, timeout=60)

    create = f'printf "%s" "{token}" | runuser -u hdfs -- "$hdfs" dfs -put - {resource}\n'
    create += f'runuser -u hdfs -- "$hdfs" dfs -chmod 600 {resource}'
    read = f'"$hdfs" dfs -cat {resource}'
    policy_url = ranger + "/service/public/v2/api/policy"
    policy_id = None
    try:
        ssh(create, privileged=True)
        refused = ssh(read, check=False)
        denial = next((line for line in refused.stderr.splitlines() if line.startswith("cat: ") and
                       ("Permission denied" in line or "AccessControlException" in line)), "")
        if (refused.returncode in (0, 126, 127, 255) or resource not in denial
                or not re.search(r"\bsiteadmin\b", denial)):
            raise RuntimeError("Expected HDFS permission denial before creating the test policy")
        policy = api(policy_url, auth, "POST", {
            "service": service, "name": "el7-field-" + token, "isEnabled": True, "isAuditEnabled": True,
            "resources": {"path": {"values": [resource], "isExcludes": False, "isRecursive": False}},
            "policyItems": [{"users": ["siteadmin"], "accesses": [{"type": "read", "isAllowed": True}]}],
        })
        policy_id = int(policy["id"])
        deadline = time.monotonic() + 180
        while time.monotonic() < deadline:
            result = ssh(read, check=False)
            if result.returncode == 0 and result.stdout == token:
                break
            time.sleep(5)
        else:
            raise RuntimeError("The ordinary SSH account could not read the file using the Ranger policy")
        print(f"Ranger policy {policy_id} allowed siteadmin to read {resource} in {service}", flush=True)

        with sync_playwright() as pw:
            browser = pw.chromium.launch(executable_path=shutil.which("google-chrome"),
                                         args=["--disable-dev-shm-usage"])
            page = browser.new_page(viewport={"width": 1600, "height": 1100})
            page.goto(ranger + "/login.jsp")
            page.locator("#username").fill(auth[0])
            try:
                page.locator("#password").fill(auth[1])
            except Exception:
                raise RuntimeError("Unable to enter the test Ranger password") from None
            page.locator("#signIn").click()
            expect(page.locator("#signIn")).to_be_hidden(timeout=30000)
            filters = urlencode({"resourceName": resource})
            page.goto(ranger + "/index.html#!/reports/audit/bigData?" + filters)
            facet = page.locator(".visual_search .search_facet").filter(has_text=re.compile("Resource Name", re.I))
            expect(facet).to_be_visible()
            expect(facet.locator("input").first).to_have_value(resource)
            refresh = page.locator('button[data-id="refresh"]')
            query_deadline = time.monotonic() + 180
            matches = {}
            while time.monotonic() < query_deadline:
                with page.expect_response(lambda r: "/service/assets/accessAudit" in r.url) as received:
                    refresh.click()
                response = received.value
                if not response.ok:
                    raise RuntimeError(f"Ranger returned HTTP {response.status} for the access audit")
                if resource not in parse_qs(urlsplit(response.url).query).get("resourcePath", []):
                    raise RuntimeError("The audit request did not apply the visible Resource Name filter")
                events = response.json()["vXAccessAudits"]
                for item in events:
                    # Ranger HDFS stores the operation in accessType and the permission in action.
                    if (item.get("requestUser") == "siteadmin" and item.get("resourcePath") == resource
                            and item.get("accessResult") == 1 and item.get("action") == "read"
                            and item.get("accessType") and item.get("eventId")
                            and item.get("repoName") == service and item.get("policyId") == policy_id):
                        matches[str(item["eventId"])] = item
                if matches:
                    break
                page.wait_for_timeout(4000)
            if not matches:
                page.screenshot(path=str(evidence / "ranger-access-filter.png"))
                keys = ("requestUser", "resourcePath", "accessType", "accessResult", "repoName",
                        "policyId", "eventId", "eventTime", "action")
                print("Ranger filtered events", [{k: row.get(k) for k in keys} for row in events[:10]], flush=True)
                query = urlencode({"q": "*:*", "fq": "reqUser:siteadmin", "rows": 15,
                                   "sort": "evtTime desc", "wt": "json",
                                   "fl": "id,reqUser,resource,access,action,result,repo,policy,evtTime"})
                audits = api(solr + "/ranger_audits/select?" + query)["response"]
                print("Solr siteadmin audit events", audits, flush=True)
                raise RuntimeError("The Ranger audit page did not return the policy-authorized HDFS read")
            operation = next(iter(matches.values()))["accessType"]
            operation_name = re.compile("^" + re.escape(operation) + "$", re.I)
            row = page.get_by_role("row").filter(has_text="siteadmin").filter(has_text=resource)
            row = row.filter(has=page.get_by_role("cell", name="Allowed", exact=True)).filter(
                has=page.get_by_role("cell", name=operation_name)).first
            expect(row).to_be_visible()
            page.screenshot(path=str(evidence / "ranger-access-audit.png"))
            row.get_by_role("cell", name=operation_name).first.click()
            detail = page.locator('.modal:visible a[href*="#!/reports/audit/eventlog/"]')
            # Ranger 2.4 floats the icon, leaving its inline parent without a hit box.
            icon = detail.locator("i.fa-external-link")
            expect(icon).to_be_visible()
            target = urlsplit(detail.get_attribute("href"))
            if target.scheme != "http" or target.netloc != urlsplit(ranger).netloc:
                raise RuntimeError("The audit details link points outside the Ranger instance")
            fragment = target.fragment
            found = re.fullmatch(r"!/reports/audit/eventlog/([a-zA-Z0-9._:-]+)", fragment)
            if not found or found[1] not in matches:
                raise RuntimeError("The selected row and the filtered Ranger response have different event IDs")
            event_id = found[1]
            event = matches[event_id]
            collections = api(solr + "/admin/collections?action=LIST&wt=json")["collections"]
            hits = []
            params = urlencode({"q": '{!term f=id}' + event_id, "wt": "json", "rows": 2})
            for collection in collections:
                docs = api(solr + "/" + quote(collection, safe="") + "/select?" + params)["response"]["docs"]
                hits.extend((collection, doc) for doc in docs)
            if len(hits) != 1:
                raise RuntimeError(f"Expected one matching Solr audit event, found {len(hits)}")
            collection, doc = hits[0]
            expected = {"id": event_id, "reqUser": "siteadmin", "resource": resource,
                        "access": event["accessType"], "action": "read", "repo": service,
                        "result": 1, "policy": policy_id}
            if any(doc.get(key) != value for key, value in expected.items()) or not doc.get("evtTime"):
                raise RuntimeError("Solr did not independently confirm the Ranger audit event")
            report = {"solr_collection": collection, "solr": {k: doc[k] for k in (*expected, "evtTime")},
                      "ranger": {k: event[k] for k in ("eventId", "eventTime", "accessType", "action", "repoName",
                                                       "policyId", "accessResult", "resourcePath", "requestUser")}}
            (evidence / "ranger-access-audit.json").write_text(json.dumps(report, indent=2) + "\n")

            expect(page.locator(".modal:visible")).to_contain_text(event_id)
            page.screenshot(path=str(evidence / "ranger-access-detail.png"))
            with page.expect_popup() as popup:
                icon.click()
            event_page = popup.value
            expect(event_page).to_have_url(re.compile(re.escape("#" + fragment) + "$"))
            expect(event_page.locator("body")).to_contain_text(resource, timeout=30000)
            event_page.screenshot(path=str(evidence / "ranger-access-event.png"))
            browser.close()
    finally:
        primary_error = sys.exc_info()[1]
        failures = []
        if policy_id is not None:
            try:
                api(f"{policy_url}/{policy_id}", auth, "DELETE")
            except Exception as exc:
                failures.append(f"Ranger policy {policy_id}: {exc}")
        try:
            ssh(f'runuser -u hdfs -- "$hdfs" dfs -rm -f {resource}', privileged=True)
        except Exception as exc:
            failures.append(f"HDFS file {resource}: {exc}")
        if failures:
            message = "Cleanup failed: " + "; ".join(failures)
            if primary_error is None:
                raise RuntimeError(message)
            print(message, file=sys.stderr)
    print(f"RANGER_AUDIT_PASSED event={event_id} policy={policy_id} collection={collection}")


if __name__ == "__main__":
    main()
