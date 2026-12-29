#!/usr/bin/env bash
# Only for the disposable secure-nn field lab. Never print HTTP headers or edit data.
set -euo pipefail
kt=/etc/security/keytabs/nn.service.keytab
kinit -kt "$kt" "nn/$(hostname -f)@PROD.EXAMPLE.INTERNAL"
dir=$(hdfs getconf -confKey dfs.journalnode.edits.dir)
dir=${dir#file:}/prodns/current
edit=$(find "$dir" -type f -name 'edits_*' -printf '%f\n' |
       grep -E '^edits_[0-9]+-[0-9]+$' | sort | tail -1) || {
  echo "No finalized local edit segment for independent check"
  exit 0
}
tx=${edit#edits_}
tx=$((10#${tx%-*}))
for host in bd00{1,2,3}.field.test; do
  url="http://$host:8480/getJournal?jid=prodns&segmentTxId=$tx&inProgressOk=true"
  anonymous=$(curl --noproxy '*' -sS --max-time 25 -o /dev/null -w '%{http_code}' "$url")
  [[ $anonymous == 401 || $anonymous == 403 ]] || exit 1
  echo "Journal anonymous $host HTTP $anonymous"
  : > "$cache/result"
  status=$(curl --noproxy '*' -sS --max-time 25 --negotiate -u : -o "$cache/result" -w '%{http_code}' "$url") || status=curl-error
  reason=unknown
  if [[ $status == 200 ]]; then
    test -s "$cache/result"
    cmp "$cache/result" "$dir/$edit"
    reason=matched
  elif [[ -s $cache/result ]]; then
    reason=$(grep -aEio 'Only Namenode and another JournalNode|GSSException|Invalid signature|not authorized|authentication required|Kerberos|SPNEGO|no valid credentials|checksum failed|Invalid name|not found|Forbidden|unauthorized' "$cache/result" | sort -u | xargs || true)
  fi
  echo "Journal read $host HTTP $status $reason"
done
