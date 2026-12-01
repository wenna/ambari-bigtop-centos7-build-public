#!/usr/bin/env bash
# Disposable private network on a dedicated GitHub-hosted runner.
set -euo pipefail
umask 077
s=$(mktemp -d)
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
  - test "$i" = 3 || { mkdir -p /srv/bigtop-kit && mount -o ro LABEL=BIGTOPKIT /srv/bigtop-kit; }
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
  qemu-system-x86_64 -accel "$accel" -m "$mem" -smp 2 -display none -daemonize -serial "file:$s/serial$i" \
    -object rng-random,id=rng0,filename=/dev/urandom -device virtio-rng-pci,rng=rng0 \
    -drive "file=disk$i,if=virtio,format=qcow2" -drive "file=swap$i,if=virtio,format=qcow2" \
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
for stage in trust infra nodes; do bash ops/field-start.sh "$s" "$stage"; done
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" plan
mkdir "$s/review"
bash ops/deploy-cluster.sh "$s/site.env" ambari --export-actions "$s/review"
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" apply
ssh "${opts[@]}" siteadmin@bd001.field.test 'sudo -n /bin/bash -s' <<'SAMPLE' > "$s/start-sample" 2>&1 &
for step in {1..600}; do
  pid=$(pgrep -f '^/opt/jdk17/bin/java .*org.apache.ambari.server.controller.AmbariServer' | head -1)
  if [[ -n $pid ]]; then
    sleep 30
    cat /proc/sys/kernel/random/entropy_avail
    /opt/jdk17/bin/jcmd "$pid" Thread.print | sed -n '/^"main"/,/^$/p'
    break
  fi
  sleep 2
done
SAMPLE
if ! bash ops/deploy-cluster.sh "$s/site.env" ambari; then
  cat "$s/start-sample"
  for host in bd001.field.test bd002.field.test bd003.field.test; do
    ssh "${opts[@]}" "siteadmin@$host" 'sudo -n /bin/bash -s' <<'DIAGNOSTICS' || true
hostname -f
free -m
ss -ltn
systemctl --failed --no-pager
ps -C java -o pid,stat,%cpu,rss
for log in /var/log/ambari-server/ambari-server.{log,out} /var/log/ambari-server/ambari-server-check-database.log /var/log/ambari-agent/ambari-agent.log; do
  test -f "$log" && tail -75 "$log" | grep -Eiv 'password|secret|token'
done
journalctl -k --no-pager | grep -Ei 'out of memory|killed process|avc:.*denied' | tail -15
DIAGNOSTICS
  done
  exit 1
fi

cd "$workspace"
export FIELD_SITE="$s" AMBARI_IP=192.168.199.11
if ! /tmp/field-browser/bin/python cluster/web-lab/browser.py; then
  for i in 1 2 3; do
    ssh "${opts[@]}" "siteadmin@bd00$i.field.test" 'sudo -n /bin/bash -s' <<'FAILED' || true
hostname -f
free -m
df -h /
ls /etc/yum.repos.d
jps -l 2>/dev/null || true
hostname; hostname -f; cat /etc/hosts
find /var/log /tmp -maxdepth 5 -type f \( -iname '*hbase*log' -o -iname '*hbase*out' -o -iname '*regionserver*log' -o -iname '*master*log' \) -print0 | xargs -0r grep -hiE 'error|exception|denied|cannot|failed|unable|not found|no such|unresolved' | grep -Eiv 'password|secret|token|credential|PG!' | cut -c1-650 | sort -u | tail -50
journalctl -k --no-pager | grep -Ei 'out of memory|killed process|avc:.*denied' | tail -15
find /var/lib/ambari-agent/data -name 'errors-*.txt' -size +0 -print0 | xargs -0r grep -hiE 'error|exception|denied|cannot|failed|unable|not found|no such|mirror' | grep -Eiv 'password|secret|token|credential|PG!' | cut -c1-700 | sort -u | tail -70
FAILED
  done
  exit 1
fi
