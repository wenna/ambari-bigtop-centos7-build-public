#!/usr/bin/env bash
# 在 Web 中更改 admin 口令后，用普通管理员同步控制机和 Server 的 API 凭据。
set -euo pipefail
umask 077
(( EUID > 0 ))
site=$(realpath "${1:?请指定现场配置目录}")
source "$site/site.env"
[[ $BOOTSTRAP_USER != root && $API_NETRC == /etc/bigtop-deploy/ambari.netrc ]]
[[ -f $site/private/ambari.netrc && ! -L $site/private/ambari.netrc ]]
IFS= read -rs -p '输入已在 Ambari Web 生效的 admin 新口令：' password </dev/tty
printf '\n'
if [[ -z $password || $password == admin || $password =~ [[:space:][:cntrl:]] ]]; then
  echo '请先在 Web 设置非默认口令。EL7 netrc 口令不能包含空白或控制字符。' >&2
  exit 1
fi
candidate=$(mktemp "$site/private/.ambari.netrc.XXXXXXXX")
trap 'rm -f -- "$candidate"' EXIT
printf 'machine localhost login admin password %s\n' "$password" > "$candidate"
unset password
{
  printf 'encoded=%q\n' "$(base64 -w0 "$candidate")"
  cat <<'SERVER'
set -euo pipefail
umask 077
target=/etc/bigtop-deploy/ambari.netrc
[[ -f $target && ! -L $target ]]
tmp=$(mktemp /etc/bigtop-deploy/.ambari.netrc.XXXXXXXX)
trap 'rm -f -- "$tmp"' EXIT
printf '%s' "$encoded" | base64 -d > "$tmp"
curl -fsS --noproxy '*' --max-time 15 --netrc-file "$tmp" \
  http://localhost:8080/api/v1/hosts | python -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("items") else 1)'
mv -fT "$tmp" "$target"
SERVER
} | ssh -p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$SSH_KNOWN_HOSTS" -i "$BOOTSTRAP_IDENTITY_FILE" \
    "$BOOTSTRAP_USER@$AMBARI_FQDN" 'sudo -n /bin/bash -s'
mv -fT "$candidate" "$site/private/ambari.netrc"
echo 'Ambari API 登录成功，Server 和控制机凭据已同步。'
