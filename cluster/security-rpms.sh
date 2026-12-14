#!/usr/bin/env bash
# Package exactly the SQL client, Ranger services and plugins for this stack.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for item in phoenix:46909812991 ranger:46915024089 infra-solr:47010927543; do
  component=${item%:*}
  id=${item#*:}
  dir=$tmp/$component
  mkdir "$dir"
  tag=c7-security-$component-$id
  if ! gh release view "$tag" >/dev/null 2>&1; then
    gh run download "$id" -n "el7-rpms-$component" -D "$dir"
    (cd "$dir"; sha256sum --quiet -c SHA256SUMS)
    gh release create "$tag" --draft --title "$component EL7 RPMs" --notes "RPMs from Actions run $id." "$dir"/*.rpm "$dir/SHA256SUMS"
  else
    gh release download "$tag" -D "$dir"
  fi
  (cd "$dir"; sha256sum --quiet -c SHA256SUMS)
done
# Ranger 2.4 loads its policy client through a private classloader. The stock
# HDFS plugin has no JacksonJsonProvider, so the NameNode exits during startup.
mkdir -p "$tmp/rpmbuild/SOURCES"
while read -r hash file; do
  artifact=${file%-1.9.13.jar}
  curl -fsSL --retry 4 --retry-all-errors --max-time 120 \
    "https://repo.maven.apache.org/maven2/org/codehaus/jackson/$artifact/1.9.13/$file" \
    -o "$tmp/rpmbuild/SOURCES/$file"
done < manifests/ranger-jackson.sha256
manifest=$PWD/manifests/ranger-jackson.sha256
(cd "$tmp/rpmbuild/SOURCES" && sha256sum -c "$manifest")
rpmbuild -bb --define "_topdir $tmp/rpmbuild" --define '_binary_payload w6.gzdio' scripts/ranger-jackson.spec
cp "$tmp"/rpmbuild/RPMS/noarch/ranger_3_3_0-jackson-*.rpm yum-staging/
cp "$tmp"/phoenix/phoenix-5.1.3-1.el7.noarch.rpm yum-staging/
for name in ambari-infra-solr ambari-infra-solr-client; do
  cp "$tmp/infra-solr/$name-3.0.0.0-SNAPSHOT.noarch.rpm" yum-staging/
done
for suffix in -admin -usersync -tagsync -hbase-plugin -hdfs-plugin -hive-plugin -yarn-plugin; do
  cp "$tmp/ranger/ranger_3_3_0${suffix}-2.4.0-1.el7.x86_64.rpm" yum-staging/
done
(cd yum-staging; sha256sum phoenix-*.rpm ranger_3_3_0*.rpm ambari-infra-solr*.rpm) > manifests/security-rpms.sha256
