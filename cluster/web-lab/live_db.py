"""Only after a fresh 11-service Kerberos wizard in the disposable field environment."""
from pathlib import Path
import subprocess
import time
import uuid

from joint_kerberos import get, run_check
from verify_ranger_audit import api as request


def test_switchover(page, api, site, nodes, role_hosts, remote, record):
    script = str(Path(__file__).with_name("live-db.sh"))
    hive, = role_hosts("HIVE_SERVER")
    ranger, = role_hosts("RANGER_ADMIN")
    token = "sw_" + uuid.uuid4().hex
    auth = ("admin", (site / "private/lab-admin_password").read_text().strip())
    url = f"http://{nodes[ranger]}:6080/service/public/v2/api/service"
    target = "bigtop-live-replica"

    def check_roles():
        if not any(s.get("type") == "hdfs" and s.get("name") == "prod_hadoop"
                   for s in request(url, auth)):
            raise RuntimeError("HDFS service absent in Ranger")

    def retry(action, name, tries=20):
        for i in range(tries):
            try:
                action()
                record("live-app", test=name, attempts=i + 1)
                return
            except Exception as exc:
                print("Live database probe", name, i + 1, type(exc).__name__, flush=True)
                if i + 1 == tries:
                    raise RuntimeError("failed database probe: " + name) from None
                time.sleep(8)

    def cli(statement):
        remote(hive, """set -eu
exec runuser -u hive -- /bin/bash -s <<'HIVE'
set -euo pipefail
umask 077
cd /tmp
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
cd "$temp"
export KRB5CCNAME=FILE:$temp/ccache
kt=/etc/security/keytabs/hive.service.keytab
principal=$(klist -kt "$kt" | awk '/@/ && !p {p=$NF} END {print p}')
kinit -kt "$kt" "$principal"
base=/usr/bigtop/3.3.0/usr/lib
export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk
export HADOOP_CONF_DIR=/etc/hadoop/conf YARN_CONF_DIR=/etc/hadoop/conf
export HADOOP_HOME=$base/hadoop HADOOP_COMMON_HOME=$base/hadoop HADOOP_LIBEXEC_DIR=$base/hadoop/libexec
export HADOOP_HDFS_HOME=$base/hadoop-hdfs HADOOP_YARN_HOME=$base/hadoop-yarn HADOOP_MAPRED_HOME=$base/hadoop-mapreduce
export HIVE_HOME=$base/hive TEZ_HOME=$base/tez
export PATH="$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HDFS_HOME/bin:$PATH"
export HIVE_CONF_DIR=/etc/hive/conf TEZ_CONF_DIR=/etc/tez/conf USE_DEPRECATED_CLI=true
export HADOOP_CLASSPATH="$TEZ_CONF_DIR:$HIVE_CONF_DIR:$TEZ_HOME/*:$TEZ_HOME/lib/*"
timeout 150 "$HIVE_HOME/bin/hive" --service cli -S -e '""" + statement + """'
HIVE
""", timeout=175)

    def sql(db, query):
        return subprocess.check_output(["docker", "exec", target, "psql", "-XAtq", "-v",
                                        "ON_ERROR_STOP=1", "-U", "postgres", "-d", db,
                                        "-c", query], text=True, timeout=20).strip()

    def create_hive():
        cli("CREATE DATABASE IF NOT EXISTS " + token)
        if sql("hive", f"""SELECT count(*) FROM "DBS" WHERE "NAME"='{token}'""") != "1":
            raise RuntimeError("Hive metadata missing on promoted primary")

    def drop_hive():
        cli("DROP DATABASE IF EXISTS " + token)
        if sql("hive", f"""SELECT count(*) FROM "DBS" WHERE "NAME"='{token}'""") != "0":
            raise RuntimeError("Hive database not removed")

    def ambari():
        if get(page, api + "?fields=Clusters/security_type")["Clusters"]["security_type"] != "KERBEROS":
            raise RuntimeError("unexpected Ambari status")

    def sessions():
        rows = subprocess.check_output(["bash", script, "sessions"], text=True, timeout=30).splitlines()
        if not {"ambari|ambari|t", "hive|hive_catalog|t", "ranger|ranger|t"}.issubset(rows):
            print("Observed DB sessions", rows, flush=True)
            raise RuntimeError("missing application TLS sessions")
        record("new-primary-tls", sessions=sorted(rows), old_primary="stopped")

    check_roles()
    try:
        # Only the short, allow-listed success messages enter the uploaded evidence.
        result = subprocess.run(["bash", script, "switch"], text=True, stdout=subprocess.PIPE, timeout=540)
        for line in result.stdout.splitlines():
            if line.startswith("LIVE_DB "):
                record("live-db", result=line)
        result.check_returncode()
        retry(ambari, "ambari-api")
        retry(check_roles, "ranger-hdfs-service")
        retry(create_hive, "hive-create-and-read", 3)
        retry(drop_hive, "hive-drop-verified", 3)
        for svc in ("HIVE", "RANGER"):
            retry(lambda: run_check(page, api, svc, svc + "_SERVICE_CHECK"), svc + "-service-check", 2)
        retry(sessions, "all-three-tls")
        record("complete")
    finally:
        subprocess.run(["bash", script, "cleanup"], timeout=45, check=True)
