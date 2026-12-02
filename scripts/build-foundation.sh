#!/usr/bin/env bash
set -euo pipefail
build_extra="${BUILD_EXTRA:-foundation}"
case "$build_extra" in
  foundation) build_extra='' ;;
  zookeeper|hadoop|tez|hive|spark|hbase|phoenix|ranger) ;;
  *) printf 'Unsupported component\n' >&2; exit 64 ;;
esac
mkdir -p artifacts
exec > >(tee artifacts/build.log) 2>&1
expected_commit='d44a5845eeffe6bab7037a3ca816cf3c9df44029'
test "$(git -C upstream/bigtop rev-parse HEAD)" = "$expected_commit"
selector_patch="$PWD/patches/bigtop/0001-selector-python3.patch"
if git -C upstream/bigtop apply --reverse --check "$selector_patch" 2>/dev/null; then
  printf 'Selector Python 3 patch is already applied.\n'
else
  git -C upstream/bigtop apply --check "$selector_patch"
  git -C upstream/bigtop apply "$selector_patch"
fi
if [[ "$build_extra" == hadoop ]]; then
  python3 scripts/apply-hadoop-catalog-lock.py
fi
if [[ "$build_extra" == tez ]]; then
  tez_patch="$PWD/patches/bigtop/0002-tez-el7-build.patch"
  if ! git -C upstream/bigtop apply --reverse --check "$tez_patch" 2>/dev/null; then
    git -C upstream/bigtop apply "$tez_patch"
  fi
fi
if [[ $build_extra == ranger ]]; then
  # The Kylin-specific Calcite fork is unavailable. Omit only the Kylin RPM and its reactor modules.
  spec=upstream/bigtop/bigtop-packages/src/rpm/ranger/SPECS/ranger.spec
  sed -i '/^%package kylin-plugin$/,/^%package /{ /^%package /{ /^%package kylin-plugin$/d; b; }; d; }; /^%files kylin-plugin$/,/^%files /{ /^%files /{ /^%files kylin-plugin$/d; b; }; d; }; s/ solr-plugin kylin-plugin / solr-plugin /' "$spec"
  sed -i 's/^mvn clean compile package install /mvn clean install /' upstream/bigtop/bigtop-packages/src/common/ranger/do-component-build
  sed -i '/^mvn clean/i sed -i "/<module>plugin-kylin</d; /<module>ranger-kylin-plugin-shim</d" pom.xml' upstream/bigtop/bigtop-packages/src/common/ranger/do-component-build
fi
sha256sum "$selector_patch" > artifacts/patch-SHA256SUMS
git -C upstream/bigtop diff > artifacts/applied.patch
mkdir -p .build-cache/m2
if [[ "$build_extra" == hive ]]; then
  parent=.build-cache/m2/org/apache/apache/18
  mkdir -p "$parent"
  curl -fsSL --retry 5 --retry-all-errors --max-time 120 \
    https://repo.maven.apache.org/maven2/org/apache/apache/18/apache-18.pom -o "$parent/apache-18.pom"
  echo "7831307285fd475bbc36b20ae38e7882f11c3153b1d5930f852d44eda8f33c17  $parent/apache-18.pom" | sha256sum -c -
  printf 'apache-18.pom>central=\n' > "$parent/_remote.repositories"
fi
if [[ "$build_extra" == hadoop ]]; then
  printf 'Stage: prefetch verified dependency after recorded Maven connection reset\n'
  bash scripts/preseed-hadoop-dependency.sh
fi
build_image='bigtop/slaves@sha256:f3a7a76cd5bdbbd8ed9cf5bbbde055b09e6f54d8f7581928175f91e773715235'
printf 'Stage: pull fixed build image\n'
docker pull --platform linux/amd64 "$build_image"
docker image inspect "$build_image" --format '{{json .}}' > artifacts/build-image.json
free_bytes=$(df -B1 --output=avail . | tail -1 | tr -d ' ')
printf 'Available bytes after pulling image: %s\n' "$free_bytes"
if (( free_bytes < 5 * 1024 * 1024 * 1024 )); then
  printf 'RESOURCE_LIMIT: less than 5 GiB remains; stopping before compilation.\n'
  exit 78
fi
printf 'Stage: build Bigtop 3.3.0 foundation packages\n'
build_user=()
maven_cache=/root/.m2/repository
if [[ $build_extra == hbase || $build_extra == phoenix || $build_extra == ranger ]]; then
  (( EUID != 0 )) || { echo "Launch the HBase build as an unprivileged user" >&2; exit 64; }
  mkdir -p .build-cache/hbase-home/.m2
  identity_dir="$PWD/.build-cache/hbase-identity"
  mkdir -p "$identity_dir"
  for database in passwd group; do
    docker run --rm --user "$(id -u):$(id -g)" --network none "$build_image" cat "/etc/$database" > "$identity_dir/$database"
  done
  if ! awk -F: -v uid="$(id -u)" '$3 == uid { found=1 } END { exit !found }' "$identity_dir/passwd"; then
    printf 'hbasebuilder:x:%s:%s:HBase RPM builder:/build-home:/bin/bash\n' "$(id -u)" "$(id -g)" >> "$identity_dir/passwd"
  fi
  if ! awk -F: -v gid="$(id -g)" '$3 == gid { found=1 } END { exit !found }' "$identity_dir/group"; then
    printf 'hbasebuilder:x:%s:\n' "$(id -g)" >> "$identity_dir/group"
  fi
  build_user=(--user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges
              -v "$identity_dir/passwd:/etc/passwd:ro" -v "$identity_dir/group:/etc/group:ro"
              -v "$PWD/.build-cache/hbase-home:/build-home" -e HOME=/build-home
              -e JAVA_TOOL_OPTIONS=-Duser.home=/build-home -e GRADLE_USER_HOME=/build-home/.gradle)
  if [[ $build_extra == phoenix || $build_extra == ranger ]]; then
    printf '%s\n' '<settings><mirrors><mirror><id>central-google</id><mirrorOf>central</mirrorOf><url>https://maven-central.storage-download.googleapis.com/maven2</url></mirror></mirrors></settings>' > .build-cache/hbase-home/.m2/settings.xml
  fi
  maven_cache=/build-home/.m2/repository
fi
docker run --rm --platform linux/amd64 --memory 5g --cpus 2 -e BUILD_EXTRA="$build_extra" \
  "${build_user[@]}" \
  -v "$PWD/upstream/bigtop:/ws" \
  -v "$PWD/.build-cache/m2:$maven_cache" -w /ws "$build_image" \
  bash -lc 'source /etc/profile.d/bigtop.sh; tasks=(bigtop-select-pkg bigtop-utils-pkg); options=(); if [[ -n "$BUILD_EXTRA" ]]; then tasks+=("${BUILD_EXTRA}-pkg"); fi; if [[ "$BUILD_EXTRA" == hadoop ]]; then options+=(-Dbuildwithdeps=true); fi; ./gradlew --no-daemon "${tasks[@]}" "${options[@]}" -PparentDir=/usr/bigtop -PpkgSuffix -PbuildThreads=2 repo'
printf 'Stage: RPM metadata\n'
docker run --rm --platform linux/amd64 -v "$PWD/upstream/bigtop/output:/rpms:ro" \
  "$build_image" bash -lc 'find /rpms -type f -name "*.rpm" -exec rpm -qp --qf "%{NAME} %{VERSION}-%{RELEASE} %{ARCH}\n" {} +' \
  | tee artifacts/rpm-metadata.txt
