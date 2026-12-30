#!/usr/bin/env bash
# End of the disposable lab. Never export database dumps or credentials as evidence.
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${FIELD_RESILIENCE:-} =~ ^(all|postgres|tez-recovery)$ && $EUID -ne 0 ]]
site=$(realpath -e "$1")
[[ $site == "$FIELD_SITE" && $site == /tmp/tmp.* && -e $site/admin ]]
d=$(mktemp -d)
trap 'rm -rf -- "$d"' EXIT
sshcmd=(ssh -i "$site/admin" -o BatchMode=yes -o StrictHostKeyChecking=yes
        -o "UserKnownHostsFile=$site/known_hosts" -o ConnectTimeout=10 siteadmin@192.168.199.11 'sudo -n /bin/bash -s')
timeout 720 "${sshcmd[@]}" < cluster/web-lab/pg-dr.sh
printf '%s\n' 'set -eu' 'cd /var/lib/field-evac' 'tar cf - SHA256SUMS *.dump *.probe *.rows *.tables' |
  timeout 180 "${sshcmd[@]}" | tar -xf - -C "$d" --no-same-owner --no-same-permissions
(cd "$d" && sha256sum *.dump *.probe *.rows *.tables | cmp -s - SHA256SUMS)
docker load -i kit/runtimes/postgres15-image.tar.gz >/dev/null
python3 - "$site" <<'PY'
import os, select, signal, sys
from pathlib import Path
root = Path(sys.argv[1])
targets = []
for i in range(1, 4):
    path = root / f"vm{i}.pid"
    pid = int(path.read_text().strip())
    fd = os.pidfd_open(pid)
    proc = Path("/proc") / str(pid)
    args = (proc / "cmdline").read_bytes().decode().split("\0")
    if (proc.stat().st_uid != os.getuid() or Path(args[0]).name != "qemu-system-x86_64"
            or args[args.index("-pidfile")+1] != str(path)
            or not any(a.startswith(f"file={root}/disk{i},") for a in args)):
        raise RuntimeError("unrecognized VM process")
    targets.append(fd)
for fd in targets:
    signal.pidfd_send_signal(fd, signal.SIGKILL)
for fd in targets:
    if not select.select([fd], [], [], 30)[0]:
        raise RuntimeError("VM still running")
    os.close(fd)
print("PG_DR site_offline qemu_stopped=3")
PY
bash cluster/web-lab/pg-dr.sh evacuated "$d"
