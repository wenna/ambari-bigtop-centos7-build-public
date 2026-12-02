"""Validate the site inputs shared by infrastructure provisioning and Ambari."""
import ipaddress
import json
import os
import re
import runpy
import sys
import tempfile
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

s = Path(sys.argv[1])
env = os.environ
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    runpy.run_path(str(Path(__file__).with_name("ambari-inventory.py")))["bootstrap"](
        Path(env["INVENTORY"]), root, Path(env["BOOTSTRAP_INVENTORY"]))
    plan = json.loads((root / "plan.json").read_text())
    peers = (root / "guard-addresses").read_text().splitlines()
net = ipaddress.IPv4Network(env["CLUSTER_CIDR"])
infra = ipaddress.IPv4Address(env["INFRA_IP"])
if env.get("REPO_HOST"):
    base = "https://" + env["REPO_HOST"]
    web = dict(application_repo=base + "/bigtop/3.3.0/el7/x86_64/", runtime_repo=base + "/runtime/el7/x86_64/", hive_database="hive")
    site = dict(pg_user="hive_catalog", pg_url="jdbc:postgresql://{}:{}/hive?sslmode=verify-full&sslrootcert=/etc/pki/hive/pg-ca.crt".format(env["PG_HOST"], env["PG_PORT"]))
else:
    site = json.loads(Path(env["DATA_SITE"]).read_text())
    web = json.loads((s / "web-install.json").read_text())
app, runtime = [urlsplit(web[k]) for k in ("application_repo", "runtime_repo")]
jdbc = urlsplit(site["pg_url"][5:])
ca = parse_qs(jdbc.query).get("sslrootcert", [""])[0]
if not (infra in net and all(ipaddress.IPv4Address(ip) in net for ip in peers)):
    sys.exit("Check INFRA_IP, CLUSTER_CIDR and node addresses")
if not (app.scheme == runtime.scheme == "https" and app.netloc == runtime.netloc and
        app.username is None and app.path != runtime.path and all(re.fullmatch(r"/(?:[a-zA-Z0-9._-]+/)+", u.path)
        and ".." not in u.path and not u.query and not u.fragment for u in (app,runtime))):
    sys.exit("Use two distinct HTTPS directory URLs on the same internal repository host")
if not (jdbc.scheme == "postgresql" and jdbc.hostname == env["PG_HOST"] and
        (jdbc.port or 5432) == int(env["PG_PORT"]) and jdbc.path == "/"+web["hive_database"] and
        parse_qs(jdbc.query).get("sslmode") == ["verify-full"] and env["NTP_SOURCES"].split() == [env["TIME_NAME"]]):
    sys.exit("Check the shared PostgreSQL endpoint and the time relay in site.env/site.json")
for value in (app.hostname, env["PG_HOST"], env["TIME_NAME"]):
    if not value or not re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+", value):
        sys.exit("Invalid infrastructure DNS name")
dbvalues = (env["PG_USER"], env["PG_DATABASE"], site["pg_user"], web["hive_database"])
if (any(not re.fullmatch(r"[a-z][a-z0-9_]{0,62}", x) or x in ("postgres","template0","template1") for x in dbvalues)
    or "ranger" in dbvalues or dbvalues[0] == dbvalues[2] or dbvalues[1] == dbvalues[3]):
    sys.exit("Use distinct application roles and databases")
if not re.fullmatch(r"/etc/[a-zA-Z0-9_./-]+",ca) or ".." in ca:
    sys.exit("Invalid Hive CA path")
out = Path(sys.argv[2])
(out/"web").write_text("\n".join([app.hostname, str(app.port or 443), app.path,runtime.path,site["pg_user"],web["hive_database"],ca])+"\n")
with (out/"nodes").open("w") as stream:
    for slot,ip in zip(sorted(plan),peers):
        node=plan[slot]
        print(slot, node["fqdn"],ip,int("ambari-server" in node["roles"]), file=stream)
