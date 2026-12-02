#!/usr/bin/env bash
# Build the CentOS controller dependencies separately from the Hadoop runtime.
set -euo pipefail
out=$PWD/controller-repo
mkdir -p "$out"/{Packages,keys}
cp runtime-repo/keys/* "$out/keys/"
curl --retry 3 -fsSL https://download.docker.com/linux/centos/gpg -o "$out/keys/docker.asc"
gpg --show-keys --with-colons "$out/keys/docker.asc" | awk -F: '$1=="fpr" && $10=="060A61C51B558A7F742B77AAC52FEB6B621E9F35"{ok=1} END{exit !ok}'
docker run --rm -i -v "$out:/out" -v "$PWD/runtime-repo:/runtime:ro" centos@sha256:be65f488b7764ad3638f236b7b515b3678369a5124c47b8d32916d6487418ea4 bash -se <<'BUILD'
set -uo pipefail
mkdir /tmp/repos
for area in os updates extras; do
  printf '[c7-%s]\nname=%s\nbaseurl=https://vault.centos.org/7.9.2009/%s/$basearch/\ngpgcheck=1\n' "$area" "$area" "$area"
done > /tmp/repos/sources.repo
printf '[epel7]\nname=EPEL7\nbaseurl=https://archives.fedoraproject.org/pub/archive/epel/7/$basearch/\ngpgcheck=1\n[docker-ce]\nname=Docker CE\nbaseurl=https://download.docker.com/linux/centos/7/$basearch/stable\ngpgcheck=1\n' >> /tmp/repos/sources.repo
rpm --import /out/keys/*
yum -y --setopt=reposdir=/tmp/repos install yum-plugin-downloadonly createrepo
mkdir -p /tmp/controller/etc/yum.repos.d
cp /tmp/repos/*.repo /tmp/controller/etc/yum.repos.d/
rpm --root /tmp/controller --initdb
for key in /out/keys/*; do cp "$key" /tmp/controller/field-key; rpm --root /tmp/controller --import /field-key; done
yum -y --installroot=/tmp/controller --releasever=7 --disablerepo="*" --enablerepo=c7-os,c7-updates,c7-extras,epel7,docker-ce --downloadonly --downloaddir=/out/Packages install nginx docker-ce-26.1.4 docker-ce-cli-26.1.4 containerd.io chrony openssl python3 openssh-clients policycoreutils-python krb5-server krb5-workstation
for rpm in /out/Packages/*.rpm; do rpmkeys -Kv "$rpm" | grep -Ei 'RSA/.*Signature.*: OK$' >/dev/null; done
createrepo -q /out
BUILD
