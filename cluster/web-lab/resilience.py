"""Destructive secure-HA exercises. Only invoked after secure_ha's three-VM checks."""
from contextlib import contextmanager
import re
import time
import uuid
from pathlib import Path

FENCE = "shell(/usr/local/libexec/field-fence)"
ROOT = Path(__file__).parent
LOCK = "/run/field-fence"
# Use the Java main class, UID, PID and start tick. Do not select by substring.
NN = r"""set -euo pipefail
pattern='(^| )org[.]apache[.]hadoop[.]hdfs[.]server[.]namenode[.]NameNode( |$)'
pid=$(pgrep -u hdfs -f "$pattern")
[[ $pid =~ ^[0-9]+$ ]]
identity="$pid $(awk '{print $22}' /proc/$pid/stat)"
"""
EPOCH = "set -eu; cat /hadoop/hdfs/journal/prodns/current/last-writer-epoch"


def setup(page, remote, pair):
    if len(set(pair)) != 2 or not all(re.fullmatch(r"bd00[123]\.field\.test", h) for h in pair):
        raise ValueError("not a disposable NN pair")
    for h in pair:
        remote(h, """set -euo pipefail
if ! command -v iptables >/dev/null; then
  repos=$(mktemp -d)
  trap 'rm -rf -- "$repos"' EXIT
  rpm --import /srv/bigtop-kit/controller-repo/keys/*
  for repo in controller-repo runtime-repo; do
    printf '[%s]\\nname=%s\\nbaseurl=file:///srv/bigtop-kit/%s/\\ngpgcheck=1\\n' "$repo" "$repo" "$repo"
  done > "$repos/kit.repo"
  yum -q -y --setopt="reposdir=$repos" install iptables
fi
iptables -w -L OUTPUT -n >/dev/null
install -d -m 755 /usr/local/libexec
install -d -m 755 /run/field-fence
install -d -m 700 -o hdfs /run/field-fence/outgoing
cat > /usr/local/libexec/field-fence <<'HOOK'
""" + (ROOT / "field-fence.sh").read_text() + """
HOOK
chmod 755 /usr/local/libexec/field-fence
""")
    # Set the test property in the review model before the wizard persists its config.
    page.evaluate("""v => {
        const c = require('app').router.get('highAvailabilityWizardStep3Controller');
        const k = 'dfs.ha.fencing.methods';
        c.get('serverConfigData').items.findProperty('type','hdfs-site').properties[k] = v;
        c.get('stepConfigs')[0].get('configs').forEach(p => {
            if (p.get('filename') === 'hdfs-site' && p.get('name') === k) p.set('value',v);
        });
    }""", FENCE)


@contextmanager
def isolate(remote, record, nodes, old, peer, conf):
    if conf.get("dfs.ha.fencing.methods") != FENCE:
        raise RuntimeError("Ambari did not persist the field fencer")
    for h in (old, peer):
        if remote(h, "hdfs getconf -confKey dfs.ha.fencing.methods", "hdfs").splitlines()[-1] != FENCE:
            raise RuntimeError("missing field fencer on " + h)
    epochs = {h: int(remote(h, EPOCH)) for h in nodes}
    nonce = uuid.uuid4().hex
    expected = f"{old} {nonce}"
    identity = remote(old, NN + """
pgrep -u hdfs -f '[.]DFSZKFailoverController' >/dev/null
ss -lnt | grep -E ':8020[[:space:]]' >/dev/null
echo "$identity"
""")
    if not re.fullmatch(r"[1-9]\d* \d+", identity):
        raise RuntimeError("unverified old NN")
    rules = f"""set -euo pipefail
rpc=(-s {nodes[peer]} -p tcp --dport 8020 -m comment --comment rpc_{nonce} -j REJECT --reject-with tcp-reset)
zk=(-p tcp --dport 2181 -m owner --uid-owner hdfs -m comment --comment zk_{nonce} -j DROP)
"""
    try:
        remote(peer, f"""set -eu
cd {LOCK}
test ! -e ack
test ! -e outgoing/request
echo '{expected}' > armed
chmod 644 armed
""")
        start = time.monotonic()
        remote(old, rules + """
iptables -w -I INPUT 1 "${rpc[@]}"
iptables -w -I OUTPUT 1 "${zk[@]}"
""")
        record("network-cut", old=old, peer=peer, pid=int(identity.split()[0]))
        request = remote(peer, f"""set -eu
cd {LOCK}
for t in {{1..150}}; do
  if test -s outgoing/request; then cat outgoing/request; exit 0; fi
  sleep 1
done
exit 1
""", timeout=165)
        if request != expected:
            raise RuntimeError("unmatched fencing request")
        # No successful return to ZKFC until the management plane confirms exclusion.
        record("fence-request", target=old)
        result = remote(old, NN + f"""
[[ "$identity" == '{identity}' ]]
zk=$(iptables -w -nvxL OUTPUT | awk '/zk_{nonce}/ {{print $1}}')
rpc=$(iptables -w -nvxL INPUT | awk '/rpc_{nonce}/ {{print $1}}')
echo "blocked ZK=$zk RPC=$rpc"
(( zk > 0 && rpc > 0 ))
runuser -u hdfs -- /bin/kill -KILL "$pid"
for t in {{1..30}}; do
  listeners=$(ss -lnt)
  if ! pgrep -u hdfs -f "$pattern" >/dev/null && ! grep -E ':8020[[:space:]]' <<< "$listeners" >/dev/null; then
    echo CLOSED
    exit 0
  fi
  sleep 1
done
exit 1
""")
        if not result.endswith("CLOSED"):
            raise RuntimeError("old master not fenced")
        record("fenced", host=old, result=result)
        remote(peer, f"""set -eu
cd {LOCK}
echo '{expected}' > verified
chmod 644 verified
mv -T verified ack
""")
        record("fence-ack", host=peer)
        # The caller runs the client probes with the partition still in force.
        yield start
        updated = {h: int(remote(h, EPOCH)) for h in nodes}
        record("journal-epochs", before=epochs, after=updated)
        if sum(updated[h] > epochs[h] for h in nodes) < 2:
            raise RuntimeError("new writer not confirmed by a majority")
    finally:
        remote(old, rules + """
if iptables -w -C INPUT "${rpc[@]}" 2>/dev/null; then iptables -w -D INPUT "${rpc[@]}"; fi
if iptables -w -C OUTPUT "${zk[@]}" 2>/dev/null; then iptables -w -D OUTPUT "${zk[@]}"; fi
""")
        remote(peer, f"set -eu; cd {LOCK}; rm -f -- armed ack outgoing/request")
        record("network-restored", host=old)


class Work:
    def __init__(self, remote, record, host, mode):
        self.remote, self.record, self.host, self.mode = remote, record, host, mode
        self.tag = uuid.uuid4().hex
        self.app = None

    def call(self, action):
        script = f"set -- {self.mode} {action} {self.tag}\n" + (ROOT / "continuity.sh").read_text()
        out = self.remote(self.host, script, timeout=210)
        if action == "diagnose":
            print(out[-4200:], flush=True)
            return
        return out.splitlines()[-1]

    def poll(self, state):
        deadline = time.monotonic() + 660
        while time.monotonic() < deadline:
            reply = self.call("status")
            if reply == "PENDING":
                time.sleep(8)
                continue
            if re.fullmatch(state + r" application_\d+_\d+", reply):
                return reply.split()[1]
            raise RuntimeError(f"unexpected {self.mode} worker state")
        raise TimeoutError(self.mode + " " + state)

    def start(self):
        if self.call("start") != "STARTED":
            raise RuntimeError("no client started")
        self.app = self.poll("READY")
        self.record("running-before", engine=self.mode, app=self.app)

    def finish(self):
        if self.call("release") != "RELEASED " + self.app:
            raise RuntimeError("application did not survive")
        self.record("running-after", engine=self.mode, app=self.app)
        if self.poll("PASSED") != self.app:
            raise RuntimeError("application ID changed")
        self.record("job-succeeded", engine=self.mode, app=self.app, sums={"alpha": 5, "beta": 7})

    def failure(self, exc):
        self.record("job-failed", engine=self.mode, app=self.app, cause=type(exc).__name__)
        try:
            self.call("diagnose")
        except Exception:
            pass
