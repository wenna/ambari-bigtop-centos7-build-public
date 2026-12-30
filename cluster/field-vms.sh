#!/usr/bin/env bash
# Disposable private network on a dedicated GitHub-hosted runner.
set -euo pipefail
umask 077
profile=${FIELD_PROFILE:-}
scope=$profile
if [[ $scope == secure-resilience ]]; then
  [[ ${GITHUB_ACTIONS:-} == true && ${FIELD_DRILLS:-} =~ ^(all|jobs|spark|tez|partition|postgres|tez-recovery|live-db)$ ]]
  export FIELD_RESILIENCE=$FIELD_DRILLS
  scope=secure-nn
fi
if [[ $scope == secure-nn ]]; then
  # Recreate the secured topology without re-testing RM takeover or the three databases.
  export FIELD_NN_ONLY=yes
  scope=secure-ha
fi
if [[ $scope == secure-ha ]]; then
  export FIELD_SECURE_HA=yes
fi
if [[ $scope == joint-audit || $scope == secure-ha ]]; then
  profile=joint-kerberos
  export FIELD_PROFILE=$profile
fi
if [[ $profile == ranger-audit ]]; then
  # Same installed services, only the Ranger/Solr application check.
  export FIELD_PROFILE=extended
fi
s=$(mktemp -d /tmp/tmp.XXXXXXXXXX)
workspace=$PWD
cd "$s"
sudo apt-get -qq update
sudo apt-get -qy install --no-install-recommends qemu-system-x86 qemu-utils dnsmasq-base chrony cloud-image-utils genisoimage
curl -fLsS --retry 3 https://cloud.centos.org/centos/7/images/CentOS-7-x86_64-GenericCloud-2211.qcow2c -o base
echo '8540fcfb73b41d2322644b7c4301b52cb1753c6daf9539866214d725870db673  base' | sha256sum -c -
genisoimage -quiet -r -V BIGTOPKIT -o kit.iso "$workspace/kit"
sudo ip link add btlab type bridge
sudo ip addr add 192.168.199.1/24 dev btlab
sudo ip link set btlab up
sudo dnsmasq --interface=btlab --bind-interfaces --except-interface=lo --no-resolv \
  --dhcp-range=192.168.199.11,192.168.199.13,12h \
  --dhcp-host=52:54:00:00:00:01,192.168.199.11 --dhcp-host=52:54:00:00:00:02,192.168.199.12 --dhcp-host=52:54:00:00:00:03,192.168.199.13
# Private network has no upstream time server. Simulate a trusted lab clock.
sudo mkdir -p /etc/chrony/conf.d
printf 'local stratum 8\n' | sudo tee /etc/chrony/conf.d/ci-clock.conf >/dev/null
mkdir host-keys
ssh-keygen -q -t ed25519 -N '' -f admin
opts=(-i "$s/admin" -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$s/known_hosts" -o ConnectTimeout=3)
for i in 1 2 3; do
  host=bd00$i.field.test
  sudo ip tuntap add dev "bttap$i" mode tap user "$(id -un)"
  sudo ip link set "bttap$i" master btlab
  sudo ip link set "bttap$i" up
  qemu-img create -q -f qcow2 -F qcow2 -b "$PWD/base" "disk$i" 20G
  qemu-img create -q -f qcow2 "swap$i" 6G
  cat > userdata <<EOF
#cloud-config
fqdn: $host
users:
  - name: siteadmin
    shell: /bin/bash
    sudo: 'ALL=(root) NOPASSWD: /bin/bash -s'
    ssh_authorized_keys:
      - $(cat admin.pub)
runcmd:
  - mkswap /dev/vdb && swapon /dev/vdb
  - mkdir -p /srv/bigtop-kit && mount -o ro LABEL=BIGTOPKIT /srv/bigtop-kit
  - sed -i '/^PermitRootLogin /d; 1iPermitRootLogin no' /etc/ssh/sshd_config
  - echo 'Defaults:siteadmin !requiretty' > /etc/sudoers.d/90-field-siteadmin
  - chmod 440 /etc/sudoers.d/90-field-siteadmin
  - systemctl reload sshd
  - cat /etc/ssh/ssh_host_ed25519_key.pub > /dev/ttyS0
EOF
  printf 'instance-id: field-%s\nlocal-hostname: %s\n' "$i" "$host" > metadata
  cloud-localds "seed$i" userdata metadata
  accel=tcg
  if [[ -c /dev/kvm ]]; then sudo setfacl -m "u:$(id -un):rw" /dev/kvm; accel=kvm; fi
  mem=3900; [[ $i != 1 ]] || mem=5000
  qemu-system-x86_64 -accel "$accel" -m "$mem" -smp 2 -display none -daemonize -pidfile "$s/vm$i.pid" -serial "file:$s/serial$i" \
    -object rng-random,id=rng0,filename=/dev/urandom -device virtio-rng-pci,rng=rng0 \
    -drive "file=$s/disk$i,if=virtio,format=qcow2" -drive "file=swap$i,if=virtio,format=qcow2" \
    -drive "file=seed$i,media=cdrom,readonly=on,format=raw" \
    -drive file=kit.iso,media=cdrom,readonly=on,format=raw -nic "tap,ifname=bttap$i,script=no,downscript=no,model=virtio-net-pci,mac=52:54:00:00:00:0$i"
done
for i in 1 2 3; do
  host=bd00$i.field.test
  for attempt in {1..120}; do grep -q '^ssh-ed25519 ' "serial$i" && break; sleep 4; done
  key=$(grep -m1 '^ssh-ed25519 ' "serial$i" | tr -d '\r') || { tail -40 "serial$i"; exit 1; }
  printf '%s\n' "$key" > "$s/host-keys/bd00$i.pub"
done
cd "$workspace/kit"
ex=ops/examples/10-nodes
cp "$ex"/{access.env,site.env,site.json,foundation.env} "$s/"
cp ../kit-manifest.sha256 "$s/"
python3 ops/generate-inventory.py --nodes 3 --domain field.test --web-out "$s/web-install.json" > "$s/hosts.csv"
printf 'slot,address\nbd001,192.168.199.11\nbd002,192.168.199.12\nbd003,192.168.199.13\n' > "$s/bootstrap.csv"
sed -i "s|\$HOME/bigtop-deploy|$s|g; s|bd004.prod.example.internal|bd001.field.test|; s|^REQUIRED_MOUNTS=.*|REQUIRED_MOUNTS=/|; s|^WORKER_MOUNTS=.*|WORKER_MOUNTS=''|; s|^SSH_IDENTITY_FILE=.*|SSH_IDENTITY_FILE=$s/deploy|" "$s/site.env"
sed -i "s|^BOOTSTRAP_IDENTITY_FILE=.*|BOOTSTRAP_IDENTITY_FILE=$s/admin|;s/GENERATE_DEPLOY_KEY=0/GENERATE_DEPLOY_KEY=1/" "$s/access.env"
sed -i 's|192.0.2.5$|192.168.199.1|;s|192.0.2.0/24|192.168.199.0/24|' "$s/foundation.env"
jq '.nm_memory_mb=1024 | .nm_vcores=1 | .task_memory_mb=512 | .datanode_dirs=["/data/hdfs/data"] | .nm_local_dirs=["/data/yarn/local"]' "$s/site.json" > "$s/site.small"
mv "$s/site.small" "$s/site.json"
python3 ops/web-install-values.py --inventory "$s/hosts.csv" --site "$s/site.json" --web "$s/web-install.json" > "$s/wizard-values.txt"
# All operator commands run inside bd001, also the Ambari Server and a data node.
sudo systemctl restart chrony
printf 'allow 192.168.199.0/24\n' | sudo tee -a /etc/chrony/conf.d/ci-clock.conf >/dev/null
sudo systemctl restart chrony
for i in 1 2 3; do
  printf '192.168.199.1%s %s\n' "$i" "$(cat "$s/host-keys/bd00$i.pub")"
done > "$s/known_hosts"
controller=siteadmin@192.168.199.11
peer_site=/home/siteadmin/ambari-site
ssh "${opts[@]}" "$controller" "mkdir -p -m 700 $peer_site/host-keys /home/siteadmin/.ssh"
scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$s/admin" "$s/admin.pub" "$controller:/home/siteadmin/.ssh/"
ssh "${opts[@]}" "$controller" 'mv ~/.ssh/admin ~/.ssh/site-bootstrap && mv ~/.ssh/admin.pub ~/.ssh/site-bootstrap.pub'
for i in 1 2 3; do
  scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$s/host-keys/bd00$i.pub" "$controller:$peer_site/host-keys/bd00$i.field.test.pub"
done
cp ops/examples/web-first/management.env "$s/management.env"
sed -i 's/192.0.2.11$/192.168.199.11/;s|192.0.2.0/24|192.168.199.0/24|;s/192.0.2.1$/192.168.199.1/;s/bd001.prod.example.internal/bd001.field.test/' "$s/management.env"
printf 'fqdn,address\n' > "$s/nodes.csv"
for i in 1 2 3; do echo "bd00$i.field.test,192.168.199.1$i" >> "$s/nodes.csv"; done
scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$s"/{management.env,nodes.csv,kit-manifest.sha256} "$controller:$peer_site/"
ssh "${opts[@]}" "$controller" "cd /srv/bigtop-kit && bash ops/install-management.sh $peer_site install && bash ops/install-management.sh $peer_site kdc"
if [[ $profile == joint-kerberos ]]; then
  ssh "${opts[@]}" "$controller" "bash -s -- $peer_site" < "$workspace/ops/prepare-kerberos-audit.sh"
fi
if [[ $scope == secure-ha ]]; then
  ssh "${opts[@]}" "$controller" "bash -s -- $peer_site" < "$workspace/ops/prepare-secure-ha.sh"
  scp -r -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" \
    "$workspace/ops/prepare-journal-ha.sh" "$workspace/ops/hdfs-17276" "$controller:$peer_site/"
fi
mkdir -p "$s/private"
scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$controller:$peer_site/private/hive.password" "$s/private/"
scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$controller:$peer_site/private/kdc-admin.password" "$s/private/"
cd "$workspace"
if [[ ${FIELD_PROFILE:-} == extended || $profile == joint-kerberos ]]; then
  scp -o Port=22 -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$s/known_hosts" -i "$s/admin" "$controller:$peer_site/private/ranger.password" "$s/private/"
fi
export FIELD_SITE="$s" AMBARI_IP=192.168.199.11
wizard_status=0
if [[ $profile == kerberos || $profile == joint-kerberos ]]; then
  # Verify the actual administrative service ticket and remote kadmind, not just the TGT.
  ssh "${opts[@]}" "$controller" 'sudo -n /bin/bash -s' <<'KDC'
set -eu
export KRB5_CONFIG=/etc/bigtop-kdc/client.conf
read -r realm admin_host < /etc/bigtop-kdc/complete
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
export KRB5CCNAME="FILE:$cache/ticket"
kinit -S kadmin/admin "ambari/admin@$realm" < /etc/bigtop-kdc/admin.password
klist
kadmin -c "$cache/ticket" -p "ambari/admin@$realm" -r "$realm" -s "$admin_host" -q "getprinc ambari/admin@$realm" | grep -Fx "Principal: ambari/admin@$realm"
KDC
fi
if ! /tmp/field-browser/bin/python cluster/web-lab/browser.py; then
  for i in 1 2 3; do
    ssh "${opts[@]}" "siteadmin@192.168.199.1$i" 'sudo -n /bin/bash -s' <<'FAILED' || true
hostname -f
free -m
df -h /
ls /etc/yum.repos.d
jps -l 2>/dev/null || true
hostname; hostname -f; cat /etc/hosts
getent hosts 192.168.199.11 || true
for f in /var/lib/ambari-agent/tmp/zkSmoke.out /var/log/krb5kdc.log /var/log/zookeeper/*.log; do
  [[ -f $f ]] || continue
  grep -Ei 'sasl|gss|principal unknown|not found in Kerberos|server_not_found|preauth_failed|failed to find|mechanism level|loginexception|authfailed' "$f" | grep -Eiv 'password|secret|token' | cut -c1-650 | tail -18
done
find /var/log /tmp -maxdepth 5 -type f \( -iname '*hbase*log' -o -iname '*hbase*out' -o -iname '*regionserver*log' -o -iname '*master*log' \) -print0 | xargs -0r grep -hiE 'error|exception|denied|cannot|failed|unable|not found|no such|unresolved' | grep -Eiv 'password|secret|token|credential|PG!' | cut -c1-650 | sort -u | tail -50
journalctl -k --no-pager | grep -Ei 'out of memory|killed process|avc:.*denied' | tail -15
find /var/lib/ambari-agent/data -name 'errors-*.txt' -size +0 -print0 | xargs -0r grep -hiE 'error|exception|denied|cannot|failed|unable|not found|no such|mirror' | grep -Eiv 'password|secret|token|credential|PG!' | cut -c1-700 | sort -u | tail -70
FAILED
  done
  # On an extended deployment warning, still test both applications in this VM set.
  if [[ ${FIELD_PROFILE:-} == extended ]]; then
    [[ -f web-evidence/09-install.png ]] || exit 1
  else
    [[ -f web-evidence/k07-COMPLETED.png ]] || exit 1
  fi
  wizard_status=1
fi
if [[ $scope == secure-ha ]]; then
  if [[ ${FIELD_RESILIENCE:-} =~ ^(all|postgres|tez-recovery)$ ]]; then
    bash cluster/web-lab/site-loss.sh "$s" | tee web-evidence/site-loss.log
  fi
  exit "$wizard_status"
elif [[ ${FIELD_PROFILE:-} == extended ]]; then
  status=$wizard_status
  if [[ $profile != ranger-audit ]]; then
    timeout 300 ssh "${opts[@]}" "$controller" 'timeout 280 bash -s' < ops/verify-phoenix.sh || status=1
  fi
  if ! timeout 600 /tmp/field-browser/bin/python cluster/web-lab/verify_ranger_audit.py; then
    status=1
    ssh "${opts[@]}" "$controller" 'sudo -n /bin/bash -s' <<'AUDIT'
grep -Ei 'audit|solr|NoClassDefFound|ClassNotFound' /var/log/hadoop/hdfs/*-namenode-*.log |
  grep -Eiv 'password|passphrase|secret|token|credential|authorization|PG!|R9!' | cut -c1-400 | tail -50
AUDIT
  fi
  exit "$status"
else
  { if [[ $profile == joint-kerberos ]]; then echo 'CHECK_FILE=yes'; fi; cat cluster/web-lab/verify-secure-hdfs.sh; } |
    ssh "${opts[@]}" "$controller" 'sudo -n /bin/bash -s' | tee "$s/hdfs-check.log" || wizard_status=1
  if [[ $profile == joint-kerberos && -f web-evidence/k08-COMPLETED.png ]]; then
    if ! /tmp/field-browser/bin/python cluster/web-lab/joint_kerberos.py; then
      wizard_status=1
      for i in 1 2; do
        ssh "${opts[@]}" "siteadmin@192.168.199.1$i" 'sudo -n /bin/bash -s' <<'AUDIT'
for f in /var/log/hadoop/hdfs/*-namenode-*.log /var/log/ranger/admin/xa_portal.log /var/log/ambari-infra-solr/solr.log; do
  [[ -f $f ]] || continue
  echo "$f"
  grep -Ei 'JAAS config|KerberosJAASConfigUser|Krb5HttpClientBuilder|KerberosAction' "$f" |
    grep -Eiv 'password|passphrase|secret|token|credential|authorization|PG!|R9!' | cut -c1-400 | tail -15
  grep -Ei 'audit|solr|GSS|SASL|kerberos|spnego' "$f" | grep -Ei 'fail|error|warn|exception|denied|unauthori|forbidden' |
    grep -Eiv 'password|passphrase|secret|token|credential|authorization|PG!|R9!|keytab' | cut -c1-400 | tail -18
done
AUDIT
      done
    fi
    if [[ $scope != joint-audit ]]; then
      timeout 360 ssh "${opts[@]}" "$controller" 'timeout 340 bash -s -- hbase kerberos' < ops/verify-phoenix.sh || wizard_status=1
    fi
  fi
  exit "$wizard_status"
fi
