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
cp "$tmp"/phoenix/phoenix-5.1.3-1.el7.noarch.rpm yum-staging/
for name in ambari-infra-solr ambari-infra-solr-client; do
  cp "$tmp/infra-solr/$name-3.0.0.0-SNAPSHOT.noarch.rpm" yum-staging/
done
for suffix in -admin -usersync -tagsync -hbase-plugin -hdfs-plugin -hive-plugin -yarn-plugin; do
  cp "$tmp/ranger/ranger_3_3_0${suffix}-2.4.0-1.el7.x86_64.rpm" yum-staging/
done
(cd yum-staging; sha256sum phoenix-*.rpm ranger_3_3_0*.rpm ambari-infra-solr*.rpm) > manifests/security-rpms.sha256
