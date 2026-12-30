#!/usr/bin/env bash
# Only for disposable field VMs. The controller supplies mode, action and an opaque run ID.
set -euo pipefail
[[ $(hostname -f) =~ ^bd00[123]\.field\.test$ && $# == 3 && $3 =~ ^[a-f0-9]{32}$ ]]
case "$1" in
  spark) account=ambari-qa ;;
  tez) account=hive ;;
  *) exit 64 ;;
esac
exec runuser -u "$account" -- /bin/bash -s -- "$@" <<'CLIENT'
set -euo pipefail
umask 077
export LC_ALL=C
export mode=$1 action=$2 tag=$3
(( EUID > 0 ))
export work="/tmp/continuity-$mode-$tag"
if [[ $action == start ]]; then mkdir -m 700 "$work"; fi
[[ -d $work && ! -L $work && -O $work && $(stat -c %a "$work") == 700 ]]
cd "$work"
base=/usr/bigtop/3.3.0/usr/lib
export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk
export HADOOP_CONF_DIR=/etc/hadoop/conf YARN_CONF_DIR=/etc/hadoop/conf
export HADOOP_HOME=$base/hadoop HADOOP_COMMON_HOME=$base/hadoop HADOOP_LIBEXEC_DIR=$base/hadoop/libexec
export HADOOP_HDFS_HOME=$base/hadoop-hdfs HADOOP_YARN_HOME=$base/hadoop-yarn HADOOP_MAPRED_HOME=$base/hadoop-mapreduce
export SPARK_HOME=$base/spark HIVE_HOME=$base/hive TEZ_HOME=$base/tez
export PATH="$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HDFS_HOME/bin:$HADOOP_YARN_HOME/bin:$PATH"
export KRB5CCNAME=FILE:$work/ticket
export data=/tmp/continuity-$mode-$tag
if [[ $mode == spark ]]; then export kind=SPARK; else export kind=TEZ; fi

diagnose() {
  for log in job.log status.log yarn.log; do
    [[ -s $log ]] || continue
    grep -Ei 'error|exception|denied|not found|caused by|cannot|failed|diagnostic|state[[:space:]]*:|application_[0-9]+_[0-9]+' "$log" |
      grep -Eiv 'pass(word|phrase)|secret|credential|token|keytab|authorization|PG!|R9!|jdbc:|KRB5CC' |
      cut -c1-320 | tail -15 || true
  done
}

report() {
  [[ $1 =~ ^application_[0-9]+_[0-9]+$ ]] || return 1
  timeout 40 yarn application -status "$1" >status.log 2>&1 || return 1
  grep -Eq "^[[:space:]]*Application-Type[[:space:]]*:[[:space:]]*$kind[[:space:]]*$" status.log || return 1
  grep -Eq "^[[:space:]]*State[[:space:]]*:[[:space:]]*$2[[:space:]]*$" status.log
}

spark_job() {
  cat > Continuity.java <<'JAVA'
import org.apache.spark.SparkConf;
import org.apache.spark.api.java.JavaSparkContext;
import scala.Tuple2;
public final class Continuity {
  public static void main(String[] args) {
    final String dir = args[0];
    try (JavaSparkContext sc = new JavaSparkContext(new SparkConf())) {
      final String id = sc.sc().applicationId();
      sc.textFile(dir + "/input", 1).coalesce(1)
        .mapToPair(line -> {
          if (!id.equals(Gate.hold(dir))) throw new IllegalStateException("YARN ID mismatch");
          String[] row = line.split(",");
          return new Tuple2<>(row[0], Integer.valueOf(row[1]));
        })
        .reduceByKey(Integer::sum, 1)
        .map(row -> id + "\t" + row._1 + "\t" + row._2)
        .saveAsTextFile(dir + "/output");
    }
  }
}
JAVA
  export SPARK_CONF_DIR=$work/spark
  mkdir "$SPARK_CONF_DIR"
  export SPARK_DIST_CLASSPATH
  SPARK_DIST_CLASSPATH=$(hadoop classpath --glob)
  javac -proc:none -cp "$SPARK_HOME/jars/*:$SPARK_DIST_CLASSPATH" -d classes Gate.java Continuity.java
  jar cf continuity.jar -C classes .
  "$SPARK_HOME/bin/spark-submit" --master yarn --deploy-mode cluster --class Continuity \
    --name "continuity_$tag" --driver-memory 512m --executor-memory 512m --executor-cores 1 \
    --num-executors 1 --conf spark.dynamicAllocation.enabled=false --conf spark.yarn.populateHadoopClasspath=true \
    --conf spark.yarn.submit.waitAppCompletion=true --conf spark.yarn.maxAppAttempts=1 \
    --conf spark.task.maxFailures=1 --conf spark.speculation=false "$work/continuity.jar" "$fs$data"
  hdfs dfs -test -e "$data/output/_SUCCESS"
  hdfs dfs -cat "$data/output/part-*" >rows
}

tez_job() {
  cat > Hold.java <<'JAVA'
import org.apache.hadoop.hive.ql.exec.UDF;
import org.apache.hadoop.io.Text;
public final class Hold extends UDF {
  public Text evaluate(Text label, Text dir) throws Exception {
    if (label == null) throw new IllegalArgumentException("null label");
    return new Text(Gate.hold(dir.toString()));
  }
}
JAVA
  export HIVE_CONF_DIR=/etc/hive/conf TEZ_CONF_DIR=/etc/tez/conf USE_DEPRECATED_CLI=true
  export HADOOP_CLASSPATH="$TEZ_CONF_DIR:$HIVE_CONF_DIR:$TEZ_HOME/*:$TEZ_HOME/lib/*"
  javac -proc:none -cp "$HIVE_HOME/lib/*:$(hadoop classpath --glob)" -d classes Gate.java Hold.java
  jar cf continuity.jar -C classes .
  cat > check.sql <<SQL
ADD JAR $work/continuity.jar;
CREATE TEMPORARY FUNCTION hold_$tag AS 'Hold';
CREATE EXTERNAL TABLE continuity_$tag (label STRING, amount INT) ROW FORMAT DELIMITED FIELDS TERMINATED BY ',' STORED AS TEXTFILE LOCATION '$data/input';
INSERT OVERWRITE DIRECTORY '$fs$data/output' ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t' STORED AS TEXTFILE
SELECT hold_$tag(label,'$fs$data'), label, sum(amount) FROM continuity_$tag GROUP BY hold_$tag(label,'$fs$data'), label;
DROP TABLE continuity_$tag;
SQL
  "$HIVE_HOME/bin/hive" --service cli -S \
    --hiveconf hive.execution.engine=tez --hiveconf hive.fetch.task.conversion=none \
    --hiveconf hive.exec.mode.local.auto=false --hiveconf hive.compute.query.using.stats=false \
    --hiveconf hive.tez.container.size=768 --hiveconf hive.tez.java.opts=-Xmx512m \
    --hiveconf tez.am.resource.memory.mb=768 --hiveconf tez.am.launch.cmd-opts=-Xmx512m \
    --hiveconf tez.runtime.io.sort.mb=96 --hiveconf tez.local.mode=false \
    --hiveconf hive.vectorized.execution.enabled=false --hiveconf hive.query.name="continuity_$tag" \
    --hiveconf hive.exec.compress.output=false -f check.sql
  # Only compare the committed HDFS rows. The CLI can emit startup messages on stdout.
  hdfs dfs -cat "$data/output/*" >rows
}

worker() {
  trap 'if [[ ! -s passed ]]; then touch failed; fi' EXIT
  [[ $(hdfs getconf -confKey hadoop.security.authentication) == kerberos ]]
  fs=$(hdfs getconf -confKey fs.defaultFS)
  fs=${fs%/}
  [[ $fs == hdfs://* ]]
  if [[ $mode == tez ]]; then [[ $fs == hdfs://prodns ]]; fi
  mkdir classes
  hdfs dfs -mkdir -p "$data/input"
  printf 'alpha,2\nbeta,7\nalpha,3\n' | hdfs dfs -put - "$data/input/readings.csv"
  cat > Gate.java <<'JAVA'
import java.util.concurrent.TimeUnit;
import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.fs.FileSystem;
import org.apache.hadoop.fs.Path;
import org.apache.hadoop.fs.FSDataOutputStream;
public final class Gate {
  public static synchronized String hold(String dir) throws Exception {
    String container = System.getenv("CONTAINER_ID");
    if (container == null || !container.matches("container_(e[0-9]+_)?[0-9]+_[0-9]+_[0-9]+_[0-9]+"))
      throw new IllegalStateException("Expected a YARN task container");
    String app = container.replaceFirst("^container_(e[0-9]+_)?([0-9]+_[0-9]+)_.*$", "application_$2");
    Path marker = new Path(dir, "ready"), release = new Path(dir, "release");
    FileSystem fs = marker.getFileSystem(new Configuration());
    if (!fs.exists(marker)) {
      try (FSDataOutputStream out = fs.create(marker, false)) { out.writeBytes(app + "\n"); }
    }
    long start = System.nanoTime();
    while (!fs.exists(release)) {
      if (System.nanoTime() - start > TimeUnit.MINUTES.toNanos(12))
        throw new IllegalStateException("Timed out waiting for failover");
      Thread.sleep(2000);
    }
    return app;
  }
}
JAVA
  "${mode}_job"
  [[ -s released ]]
  app=$(cat released)
  sort rows >sorted
  if ! diff -u <(printf '%s\talpha\t5\n%s\tbeta\t7\n' "$app" "$app") sorted; then
    echo "ERROR result mismatch for $app, got $(wc -l <sorted) rows"
    exit 1
  fi
  for attempt in {1..20}; do
    if report "$app" FINISHED && grep -Eq '^[[:space:]]*Final-State[[:space:]]*:[[:space:]]*SUCCEEDED[[:space:]]*$' status.log; then
      echo "$app" >passed.tmp
      mv passed.tmp passed
      return
    fi
    sleep 4
  done
  echo 'Application did not finish successfully'
  exit 1
}

case "$action" in
  start)
    if [[ $mode == spark ]]; then
      kt=/etc/security/keytabs/smokeuser.headless.keytab
    else
      kt=/etc/security/keytabs/hive.service.keytab
    fi
    principal=$(klist -kt "$kt" | awk '/@/ && !p {p=$NF} END {print p}')
    test -n "$principal"
    kinit -kt "$kt" "$principal"
    klist -s
    nohup setsid timeout 1700 bash -euo pipefail -c "$(declare -f report worker spark_job tez_job); worker" >job.log 2>&1 </dev/null &
    echo STARTED ;;
  status)
    if [[ -s passed ]]; then
      echo "PASSED $(cat passed)"
    elif [[ -e failed ]]; then
      diagnose
      exit 1
    elif [[ -e released ]]; then
      echo PENDING
    elif timeout 30 hdfs dfs -cat "$data/ready" >observed 2>probe.log && [[ -s observed ]]; then
      app=$(cat observed)
      if ! report "$app" RUNNING; then diagnose; exit 1; fi
      mv observed ready
      echo "READY $app"
    else
      echo PENDING
    fi ;;
  release)
    [[ ! -e failed && ! -e released && -s ready ]]
    app=$(cat ready)
    report "$app" RUNNING || { diagnose; exit 1; }
    cp ready released
    timeout 90 hdfs dfs -touchz "$data/release"
    echo "RELEASED $app" ;;
  diagnose)
    app=$(grep -Eoh 'application_[0-9]+_[0-9]+' ready job.log 2>/dev/null | tail -1 || true)
    if [[ $app =~ ^application_[0-9]+_[0-9]+$ ]]; then
      timeout 30 yarn logs -applicationId "$app" >yarn.log 2>&1 || true
    fi
    diagnose ;;
  *) exit 64 ;;
esac
CLIENT
