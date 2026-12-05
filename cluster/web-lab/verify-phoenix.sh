#!/usr/bin/env bash
# Runs as the ordinary site administrator on an installed disposable client node.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
test -r /etc/hbase/conf/hbase-site.xml
test -r /usr/lib/phoenix/phoenix-client.jar
cat > PhoenixRoundTrip.java <<'JAVA'
import java.sql.*;

public class PhoenixRoundTrip {
    public static void main(String[] args) throws Exception {
        Class.forName("org.apache.phoenix.jdbc.PhoenixDriver");
        String table = "FIELD_CHECK_" + java.util.UUID.randomUUID().toString().replace("-", "");
        try (Connection db = DriverManager.getConnection("jdbc:phoenix");
             Statement sql = db.createStatement()) {
            sql.execute("CREATE TABLE " + table + " (K VARCHAR PRIMARY KEY, V INTEGER)");
            try {
                sql.executeUpdate("UPSERT INTO " + table + " VALUES ('field', 7)");
                db.commit();
                try (ResultSet rows = sql.executeQuery("SELECT V FROM " + table + " WHERE K='field'")) {
                    if (!rows.next() || rows.getInt(1) != 7 || rows.next()) {
                        throw new SQLException("Unexpected Phoenix readback");
                    }
                    System.out.println("Phoenix committed and read field=7 in " + table);
                }
            } finally {
                sql.execute("DROP TABLE " + table);
            }
        }
    }
}
JAVA
/opt/jdk17/bin/javac --release 8 PhoenixRoundTrip.java
export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk
hbase=/usr/bigtop/3.3.0/usr/lib/hbase/bin/hbase
test -x "$hbase"
client_classpath=$("$hbase" classpath)
test -n "$client_classpath"
"$JAVA_HOME/bin/java" -Xmx384m -cp ".:/etc/hbase/conf:/etc/hadoop/conf:/usr/lib/phoenix/phoenix-client.jar:$client_classpath" PhoenixRoundTrip
