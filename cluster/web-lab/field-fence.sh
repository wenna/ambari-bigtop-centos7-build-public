#!/usr/bin/env bash
# ZKFC hook for a disposable field lab only. No management credentials on the guest.
set -euo pipefail
umask 077
[[ $(id -un) == hdfs && $(hostname -f) =~ ^bd00[123]\.field\.test$ ]]
host=${target_host:-${source_host:-}}
port=${target_port:-${source_port:-}}
[[ $host =~ ^bd00[123]\.field\.test$ && $host != "$(hostname -f)" && $port == 8020 ]]
cd /run/field-fence
read -r expected nonce < armed
[[ $host == "$expected" && $nonce =~ ^[0-9a-f]{32}$ ]]
printf '%s %s\n' "$host" "$nonce" > "outgoing/request.tmp.$$"
mv -T "outgoing/request.tmp.$$" outgoing/request
for tick in {1..120}; do
  if [[ -f ack && $(stat -c %u ack) == 0 ]] && grep -Fxq "$host $nonce" ack; then
    echo "Field lab fencing confirmed $host"
    exit 0
  fi
  sleep 1
done
exit 1
