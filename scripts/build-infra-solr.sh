#!/usr/bin/env bash
set -euo pipefail
test "$(git -C upstream/ambari-infra rev-parse HEAD)" = cc48de866cf5e0a2c71b7f190cba91390b3d1339
mkdir -p artifacts/infra-solr runtimes
archive=solr-8.11.2.tgz
curl -fL --retry 3 --retry-all-errors --max-time 600 "https://archive.apache.org/dist/lucene/solr/8.11.2/$archive" -o "runtimes/$archive"
echo "22fedcc0090eda72c3c5a5ea769c93adaf7d92c5c4479993f009ef0b9d42de5bd2ed1e0565ca01f3428587d8a3836286aa3017aab157050f2bd5bc3482fdebaa  runtimes/$archive" | sha512sum -c -
image=bigtop/slaves@sha256:f3a7a76cd5bdbbd8ed9cf5bbbde055b09e6f54d8f7581928175f91e773715235
docker run --rm -i --platform linux/amd64 -v "$PWD/upstream/ambari-infra:/ws" -w /ws \
  -v "$PWD/runtimes/$archive:/tmp/$archive:ro" -v "$PWD/artifacts/infra-solr:/out" "$image" bash -se <<'BUILD'
set -eo pipefail
source /etc/profile.d/bigtop.sh
cat /etc/centos-release
java -version
mvn -version
mvn -B -ntp -pl ambari-infra-assembly -am clean package -Dbuild-rpm -DskipTests -Djdk.version=1.8 -Dsolr.tar=file:///tmp/solr-8.11.2.tgz
for name in ambari-infra-solr ambari-infra-solr-client; do
  files=(ambari-infra-assembly/target/rpm/"$name"/RPMS/*/*.rpm)
  test "${#files[@]}" -eq 1
  test "$(rpm -qp --qf '%{NAME}' "${files[0]}")" = "$name"
  cp "${files[0]}" /out/
done
cd /out
for file in *.rpm; do
  rpm -qpl "$file" > "$file.files.txt"
  rpm -qpR "$file" > "$file.requires.txt"
done
sha256sum *.rpm > SHA256SUMS
BUILD
