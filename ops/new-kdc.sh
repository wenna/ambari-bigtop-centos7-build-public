# 此脚本仅由 install-management.sh 在普通管理员授权后执行。
set -euo pipefail
umask 077
[[ $KRB_REALM =~ ^[A-Z][A-Z0-9.-]+$ && $REPO_HOST =~ ^[a-z0-9.-]+$ ]]
dir=/var/kerberos/krb5kdc
state=/etc/bigtop-kdc
if [[ -f $state/complete ]]; then
  grep -Fxq "$KRB_REALM $REPO_HOST" "$state/complete"
else
  [[ ! -e $dir/principal && ! -e $state ]] || { echo '检测到已有 KDC 或未完成的初始化，保留现场，请核对后恢复。'; exit 1; }
  for unit in krb5kdc kadmin; do ! systemctl is-active --quiet "$unit" || exit 1; done
  install -d -m 0700 "$state"
  cp -p "$dir/kdc.conf" "$dir/kadm5.acl" "$state/"
  cat > "$state/client.conf" <<EOF
[libdefaults]
 default_realm = $KRB_REALM
 dns_lookup_kdc = false
 rdns = false
[realms]
 $KRB_REALM = {
  kdc = $REPO_HOST
  admin_server = $REPO_HOST
 }
EOF
  export KRB5_CONFIG=$state/client.conf
  cat > "$dir/kdc.conf" <<EOF
[kdcdefaults]
 kdc_ports = 88
 kdc_tcp_ports = 88
[realms]
 $KRB_REALM = {
  acl_file = $dir/kadm5.acl
  supported_enctypes = aes256-cts-hmac-sha1-96:normal aes128-cts-hmac-sha1-96:normal
 }
EOF
  master=$(openssl rand -hex 32)
  printf '%s\n%s\n' "$master" "$master" | kdb5_util create -r "$KRB_REALM" -s
  printf '%s\n' "$master" > "$state/master.password"
  unset master
  admin=$(openssl rand -hex 32)
  printf '%s\n%s\n' "$admin" "$admin" | kadmin.local -r "$KRB_REALM" -q "addprinc ambari/admin@$KRB_REALM"
  printf '%s\n' "$admin" > "$state/admin.password"
  printf 'ambari/admin@%s *\n' "$KRB_REALM" > "$dir/kadm5.acl"
  for unit in krb5kdc kadmin; do
    install -d -m 0755 "/etc/systemd/system/$unit.service.d"
    printf '[Service]\nEnvironment=KRB5_CONFIG=%s/client.conf\n' "$state" > "/etc/systemd/system/$unit.service.d/bigtop.conf"
  done
  systemctl daemon-reload
  printf '%s %s\n' "$KRB_REALM" "$REPO_HOST" > "$state/complete"
fi
systemctl enable --now krb5kdc kadmin
export KRB5_CONFIG=$state/client.conf
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
export KRB5CCNAME=FILE:$cache/ticket
kinit "ambari/admin@$KRB_REALM" < "$state/admin.password"
kvno "krbtgt/$KRB_REALM@$KRB_REALM"
klist -e
rpm -q krb5-server krb5-workstation krb5-libs
