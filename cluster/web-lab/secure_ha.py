"""Destructive drills restricted to the disposable three-VM CI lab."""
import csv
import json
import os
from pathlib import Path
import re
import subprocess
import time
import uuid
from urllib.parse import urlencode

from joint_kerberos import get, run_check


def exercise(page, base, api, site, hosts, shot, out):
    with (site / "nodes.csv").open() as stream:
        nodes = {r["fqdn"]: r["address"] for r in csv.DictReader(stream)}
    if (os.getenv("GITHUB_ACTIONS") != "true" or api != "http://192.168.199.11:8080/api/v1/clusters/prod"
            or nodes != {f"bd00{i}.field.test": f"192.168.199.1{i}" for i in range(1, 4)}
            or set(hosts) != set(nodes)):
        raise ValueError("HA tests require the isolated field lab")
    start = time.monotonic()
    report = out / "ha.jsonl"

    def record(event, **details):
        row = dict(event=event, elapsed=round(time.monotonic() - start, 2), **details)
        print("HA", row, flush=True)
        with report.open("a") as stream:
            print(json.dumps(row), file=stream)

    def remote(host, script, user=None, timeout=360):
        if user:
            ticket = {"hdfs": "hdfs.headless", "yarn": "rm.service"}[user]
            script = f"""set -eu
exec runuser -u {user} -- bash -s <<'SERVICE'
set -euo pipefail
umask 077
cd /tmp
export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk HADOOP_CONF_DIR=/etc/hadoop/conf
export PATH="$PATH:/usr/bigtop/3.3.0/usr/lib/hadoop-hdfs/bin:/usr/bigtop/3.3.0/usr/lib/hadoop-yarn/bin:/usr/bigtop/3.3.0/usr/lib/hadoop/bin"
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
export KRB5CCNAME=FILE:$cache/ticket
kt=/etc/security/keytabs/{ticket}.keytab
principal=$(klist -kt "$kt" | awk '/@/ && !p {{p=$NF}} END {{print p}}')
test -n "$principal"
kinit -kt "$kt" "$principal"
klist -s
{script}
SERVICE
"""
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o",
               f"UserKnownHostsFile={site / 'known_hosts'}", "-i", str(site / "admin"),
               "siteadmin@" + nodes[host], "sudo -n /bin/bash -s"]
        result = subprocess.run(cmd, input=script, capture_output=True, timeout=timeout, text=True)
        if result.returncode:
            safe = [s[:450] for s in (result.stdout + result.stderr).splitlines()
                    if not re.search("password|secret|token|keytab|credential|PG!|R9!", s, re.I)]
            print("\n".join(safe[-18:]), flush=True)
            raise RuntimeError(f"VM action on {host} failed ({result.returncode})")
        return result.stdout.strip()

    def change(url, data):
        res = page.request.put(api + url, data=data, headers={"X-Requested-By": "HA lab"})
        if not res.ok:
            raise RuntimeError(f"Ambari {url} HTTP {res.status}")
        rid = int(res.json()["Requests"]["id"])
        record("request", path=url, id=rid, target=data)
        for _ in range(150):
            status = get(page, f"{api}/requests/{rid}")["Requests"]["request_status"]
            if status == "COMPLETED":
                return
            if status not in ("PENDING", "QUEUED", "IN_PROGRESS"):
                raise RuntimeError(f"Ambari {rid}: {status}")
            time.sleep(4)
        raise TimeoutError(rid)

    def role_hosts(role):
        result = get(page, api + "/host_components?fields=HostRoles/state")
        return sorted(r["HostRoles"]["host_name"] for r in result["items"]
                      if r["HostRoles"]["component_name"] == role and r["HostRoles"]["state"] == "STARTED")

    nn, = role_hosts("NAMENODE")
    rm, = role_hosts("RESOURCEMANAGER")
    if len(role_hosts("ZOOKEEPER_SERVER")) != 3:
        raise RuntimeError("ZooKeeper quorum incomplete")
    token = uuid.uuid4().hex
    folder = "/tmp/ha-" + token
    data = f"""test "$(hdfs dfs -cat {folder}/original | sha256sum | cut -d' ' -f1)" = "$(sha256sum {folder}/backup | cut -d' ' -f1)"
"""
    def restore(label):
        digest = remote(nn, data + f"""
hdfs dfs -put {folder}/backup {folder}/{label}
hdfs dfs -cat {folder}/{label} | cmp {folder}/backup -
sha256sum {folder}/backup | cut -d' ' -f1
""", "hdfs")
        record("hdfs-restore", target=label, digest=digest)

    nn_only = os.getenv("FIELD_NN_ONLY") == "yes"
    drills = os.getenv("FIELD_RESILIENCE")
    if drills:
        import resilience
        if not nn_only or drills not in ("all", "jobs", "spark", "tez", "partition", "postgres", "tez-recovery", "live-db"):
            raise RuntimeError("unexpected lab scope")
        record("scope", name="secure-resilience", drills=drills)
        if drills == "live-db":
            from live_db import test_switchover
            test_switchover(page, api, site, nodes, role_hosts, remote, record)
            return
        if drills == "postgres":
            return
    else:
        record("scope", name="secure-nn" if nn_only else "secure-ha")
    if not nn_only:
        backup = remote("bd001.field.test", Path(__file__).with_name("ha-restore.sh").read_text())
        if set(re.findall(r"^DB_RESTORE_OK (\w+) ", backup, re.M)) != {"ambari", "hive", "ranger"}:
            raise RuntimeError("Missing one or more successful database restores")
        for line in backup.splitlines():
            if line.startswith("DB_RESTORE_OK"):
                record("postgres-restore", result=line)
    remote(nn, f"""
mkdir -m 700 {folder}
head -c 65536 /dev/urandom > {folder}/source
hdfs dfs -mkdir {folder}
hdfs dfs -put {folder}/source {folder}/original
hdfs dfs -cat {folder}/original > {folder}/backup
cmp {folder}/source {folder}/backup
""", "hdfs")
    if not nn_only:
        restore("before")

    def wizard(service):
        hdfs = service == "HDFS"
        title = "NameNode" if hdfs else "ResourceManager"
        controller = ("highAvailability" if hdfs else "rMHighAvailability") + "WizardStep"
        page.goto(base + "/#/main/services/" + service + "/summary")
        menu = page.locator("#service-actions-dropdown-btn")
        menu.click(timeout=120000)
        action = page.locator(".service-button .dropdown-menu a:visible").filter(
            has_text=re.compile(r"Enable\s+" + title + r"\s+HA", re.I))
        action.first.wait_for(timeout=30000)
        shot(service + "-actions")
        action.first.click()
        end = 9 if hdfs else 4
        for step in range(1, end + 1):
            page.wait_for_url(f"**/highAvailability/{title}/enable/step{step}", timeout=90000)
            prefix = f"{service}-ha-{step}"
            footer = page.locator(".wizard-footer:visible")
            button = footer.locator(".btn-success:visible, [data-qa=wizard-next]:visible").last
            button.wait_for(timeout=120000)
            if step == 1 and hdfs:
                field = page.locator("#ha-step1 input")
                field.fill("prodns")
                field.press("Tab")
            if step == 2:
                key = controller + "2Controller." + ("selectedServicesMasters" if hdfs else "servicesMasters")
                role = "NAMENODE" if hdfs else "RESOURCEMANAGER"
                page.wait_for_function("""([k,r]) => {
                    let rows = require('app').router.get(k) || [];
                    return rows.filter(x=>x.get('component_name')===r && x.get('selectedHost')).length===2
                }""", arg=[key, role], timeout=90000)
                rows = page.evaluate("""k => require('app').router.get(k).map(x =>
                    [x.get('component_name'), x.get('selectedHost'), !!x.get('isInstalled')])""", key)
                masters = [host for name, host, _ in rows if name == role]
                additional, = [host for name, host, installed in rows if name == role and not installed]
                journal = {host for name, host, _ in rows if name == "JOURNALNODE"}
                record("assignment", role=role, pair=masters, additional=additional, journals=sorted(journal))
                if len(set(masters)) != 2 or not set(masters) <= set(nodes) or (hdfs and journal != set(nodes)):
                    raise RuntimeError("Unexpected master placement")
            if hdfs and step in (4, 6, 8):
                page.locator(f"#ha-step{step} .code-snippet").first.wait_for(timeout=60000)
                shot(prefix + "-instructions")
                text = page.locator(f"#ha-step{step}").inner_text()
                if nn not in text:
                    raise RuntimeError("NameNode differs from instructions")
                if step == 4:
                    subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                                    "-o", f"UserKnownHostsFile={site / 'known_hosts'}", "-i", str(site / "admin"),
                                    "siteadmin@192.168.199.11", "bash ~/ambari-site/prepare-journal-ha.sh",
                                    "~/ambari-site", *sorted(journal)], timeout=360, check=True)
                    record("journal-compat", hosts=sorted(journal))
                    remote(nn, "hdfs dfsadmin -safemode enter\nhdfs dfsadmin -saveNamespace", "hdfs")
                if step == 6:
                    remote(nn, "hdfs namenode -initializeSharedEdits -nonInteractive </dev/null", "hdfs")
                    probe = Path(__file__).with_name("ha-journal.sh").read_text()
                    reads = remote(nn, probe, "hdfs")
                    record("journal-read", result=reads)
                    if reads.count("HTTP 200 matched") != 3:
                        failed_checks.append("JournalNode authenticated reads incomplete")
                if step == 8:
                    if additional not in text:
                        raise RuntimeError("Unexpected standby")
                    remote(nn, "hdfs zkfc -formatZK -nonInteractive </dev/null", "hdfs")
                    remote(additional, "hdfs namenode -bootstrapStandby -nonInteractive </dev/null", "hdfs")
                record("manual-complete", step=step)
            if (hdfs and step in (5, 7, 9)) or (not hdfs and step == 4):
                key = controller + str(step) + "Controller.status"
                page.wait_for_function("k=>['FAILED','COMPLETED'].includes(require('app').router.get(k))",
                                       arg=key, timeout=1800000)
                status = page.evaluate("k=>require('app').router.get(k)", key)
                record("progress", step=step, service=service, status=status)
                if status != "COMPLETED":
                    raise RuntimeError(prefix + " failed")
            footer.locator(".btn-success:visible:not(.disabled):not([disabled]), "
                           "[data-qa=wizard-next]:visible:not(.disabled):not([disabled])").last.wait_for(timeout=300000)
            if hdfs and step == 3 and drills in ("all", "partition", "tez-recovery"):
                resilience.setup(page, remote, masters)
                record("field-fence-configured", hosts=masters)
            shot(prefix)
            button.click()
            if (hdfs and step in (4, 8)) or (not hdfs and step == 3):
                # If Ambari has expired the KDC session, renew through its credential dialog.
                for _ in range(90):
                    if not page.url.endswith(f"/step{step}"):
                        break
                    modal = page.locator(".modal:visible").filter(has=page.locator("input[type=password]:visible")).last
                    if modal.is_visible() and re.search("KDC|Kerberos|Admin principal|Admin session expiration", modal.inner_text(), re.I):
                        name = modal.locator("input[type=text]:visible").first
                        if name.is_visible():
                            name.fill("ambari/admin@PROD.EXAMPLE.INTERNAL")
                        pw = modal.locator("input[type=password]:visible").first
                        try:
                            pw.fill((site / "private/kdc-admin.password").read_text().strip())
                            pw.press("Tab")
                        except Exception:
                            raise RuntimeError("KDC credential dialog failed") from None
                        modal.locator('[data-qa=modal-primary]:visible, .modal-footer .btn-primary:visible').first.click()
                        modal.wait_for(state="hidden", timeout=60000)
                    elif hdfs and step == 8:
                        dialog = page.locator(".modal:visible").filter(has_text="Please confirm that you have run the manual steps")
                        if dialog.is_visible():
                            shot("HDFS-ha-8-confirm")
                            dialog.locator('[data-qa=modal-primary]:visible, .modal-footer .btn-primary:visible').first.click()
                            break
                    page.wait_for_timeout(500)
        page.wait_for_url("**/#/main/services**", timeout=90000)
        page.locator(".wizard-footer:visible").first.wait_for(state="hidden", timeout=90000)
        record("wizard-complete", service=service)

    failed_checks = []

    def yarn_clients(clock):
        # A newly elected RM may answer before all NodeManagers have registered.
        aliases = {alias: name for name, ip in nodes.items() for alias in (ip, name, name.split(".")[0])}
        deadline = time.monotonic() + 240
        while time.monotonic() < deadline:
            try:
                listing = remote(rm, "timeout 45 yarn node -list -all", "yarn", 60)
            except (RuntimeError, subprocess.TimeoutExpired):
                time.sleep(5)
                continue
            rows = re.findall(r"^\s*([\w.-]+):\d+\s+([A-Z_]+)\s+", listing, re.M)
            live = {aliases[name] for name, state in rows if name in aliases and state == "RUNNING"}
            record("yarn-registration", reported=rows, live=sorted(live))
            if live == set(nodes):
                record("yarn-connected", nodes=sorted(live), observed_seconds=round(time.monotonic()-clock, 2))
                return
            time.sleep(5)
        failed_checks.append("YARN did not report all three running NodeManagers during takeover")
        record("yarn-registration-failed")

    def switch(service, job=None):
        hdfs = service == "HDFS"
        role = "NAMENODE" if hdfs else "RESOURCEMANAGER"
        pair = role_hosts(role)
        if len(pair) != 2 or not set(pair) <= set(nodes):
            raise RuntimeError(f"Invalid {role} pair: {pair}")
        if hdfs and (role_hosts("ZKFC") != pair or set(role_hosts("JOURNALNODE")) != set(hosts)):
            raise RuntimeError("HDFS HA quorum or ZKFC incomplete")
        kind = "hdfs-site" if hdfs else "yarn-site"
        tag = get(page, api + "?fields=Clusters/desired_configs")["Clusters"]["desired_configs"][kind]["tag"]
        conf = get(page, api + "/configurations?" + urlencode({"type": kind, "tag": tag}))["items"][0]["properties"]
        ids = conf["dfs.ha.namenodes.prodns" if hdfs else "yarn.resourcemanager.ha.rm-ids"].split(",")
        endpoints = {}
        for ident in ids:
            ident = ident.strip()
            if not re.fullmatch("[a-zA-Z0-9_-]+", ident):
                raise ValueError("Invalid HA id")
            if hdfs:
                host = conf["dfs.namenode.rpc-address.prodns." + ident]
            else:
                host = conf.get("yarn.resourcemanager.hostname." + ident) or conf.get(
                    "yarn.resourcemanager.address." + ident) or conf["yarn.resourcemanager.admin.address." + ident]
            endpoints[ident] = host.split(":")[0]
        if sorted(endpoints.values()) != pair:
            raise RuntimeError(f"Unexpected {role} config: {endpoints}")
        record("ha-config", role=role, members=endpoints,
               fencing=(conf.get("dfs.ha.fencing.methods") == "shell(/bin/true)" and "no-op"
                        or conf.get("dfs.ha.fencing.methods", "").split("(")[0]) if hdfs else None)

        def state(ident):
            admin = "hdfs haadmin" if hdfs else "yarn rmadmin"
            return remote(nn if hdfs else rm, f"timeout 40 {admin} -getServiceState {ident}",
                          "hdfs" if hdfs else "yarn", 60).splitlines()[-1].strip()

        def wait(ident, expected):
            deadline = time.monotonic() + 180
            while time.monotonic() < deadline:
                try:
                    actual = state(ident)
                except (RuntimeError, subprocess.TimeoutExpired) as exc:
                    actual = type(exc).__name__
                if actual == expected:
                    return
                time.sleep(3)
            raise RuntimeError(f"{role} {ident} did not become {expected}, last result {actual}")

        for attempt in range(5):
            try:
                before = {i: state(i) for i in endpoints}
                if sorted(before.values()) != ["standby", "standby"]:
                    break
            except (RuntimeError, subprocess.TimeoutExpired):
                if attempt == 4:
                    raise
            time.sleep(5)
        if sorted(before.values()) != ["active", "standby"]:
            raise RuntimeError(f"Unsafe initial pair {before}")
        original, = [i for i in before if before[i] == "active"]
        peer, = [i for i in before if i != original]
        path = "/hosts/" + endpoints[original] + "/host_components/" + role
        record("before-stop", role=role, states=before)
        if job:
            try:
                job.start()
            except Exception as exc:
                job.failure(exc)
                failed_checks.append(job.mode + " submission failed")
                if not (hdfs and drills == "all"):
                    return
                job = None
            if before != {i: state(i) for i in endpoints}:
                raise RuntimeError("pair changed during submission")
        clock = time.monotonic()
        partition = hdfs and drills in ("all", "partition", "tez-recovery")
        try:
            if partition:
                with resilience.isolate(remote, record, nodes, endpoints[original], endpoints[peer], conf) as clock:
                    wait(peer, "active")
                    record("partition-takeover", active=peer, observed_seconds=round(time.monotonic()-clock, 2))
                    restore("partition")
            else:
                change(path, {"HostRoles": {"state": "INSTALLED"}})
                wait(peer, "active")
                if role_hosts(role) != [endpoints[peer]]:
                    raise RuntimeError("Unexpected running components while prior active is stopped")
                record("takeover", role=role, active=peer, observed_seconds=round(time.monotonic()-clock, 2))
            if hdfs and not drills:
                restore("during")
            if not hdfs:
                yarn_clients(clock)
            if job:
                try:
                    job.finish()
                except Exception as exc:
                    job.failure(exc)
                    failed_checks.append(job.mode + " continuity failed")
        finally:
            if partition:
                for _ in range(24):
                    if endpoints[original] not in role_hosts(role):
                        break
                    time.sleep(3)
            if endpoints[original] not in role_hosts(role):
                change(path, {"HostRoles": {"state": "STARTED"}})
        wait(original, "standby")
        final = {i: state(i) for i in endpoints}
        if final != {original: "standby", peer: "active"}:
            raise RuntimeError(f"Unexpected pair after restart: {final}")
        if hdfs:
            remote(nn, data, "hdfs")
        record("pair-recovered", role=role, states=final)

    wizard("YARN")
    if drills in ("all", "spark", "jobs"):
        switch("YARN", resilience.Work(remote, record, role_hosts("HIVE_SERVER")[0], "spark"))
    if not nn_only:
        switch("YARN")
    if drills != "spark":
        change("/services/HBASE", {"ServiceInfo": {"state": "INSTALLED"}})
        wizard("HDFS")
        job = (resilience.Work(remote, record, role_hosts("HIVE_SERVER")[0], "tez")
               if drills in ("all", "jobs", "tez", "tez-recovery") else None)
        switch("HDFS", job)
    for service in (() if drills else ("HDFS", "YARN", "MAPREDUCE2", "HIVE", "SPARK", "HBASE")):
        try:
            run_check(page, api, service, service + "_SERVICE_CHECK")
        except RuntimeError as err:
            failed_checks.append(str(err))
            record("service-check-failed", service=service)
            continue
        record("post-ha-service-check", service=service)
    if failed_checks:
        raise RuntimeError(failed_checks)
    remote(nn, data + f"hdfs dfs -rm -r -skipTrash {folder}\nrm -rf -- {folder}", "hdfs")
    record("complete")
