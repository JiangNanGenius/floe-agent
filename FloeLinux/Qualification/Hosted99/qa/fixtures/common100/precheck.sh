Jworker(){ setpriv --reuid=61921 --regid=61921 --clear-groups --no-new-privs --bounding-set=-all --inh-caps=-all --ambient-caps=-all env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$D/dl" TMPDIR="$D/dl/tmp" LC_ALL=C "$@"; }
Jinit(){
 [[ $PWD == "$D" ]] && sha256sum --strict --status -c wrap.sha256 && chmod 0444 runD dropD.py isolateD subset.py input-100.lock unit.sh probe.py sysroot.py receive.py wrap.sha256 || return 7
 Jworker mkdir -m 700 dl/tmp && Jworker /bin/bash -c 'test "$(id -u)" = 61921 && test "$(id -g)" = 61921 && test ! -w . && test -w dl && test -w rootfs' || return 8
 Jworker /usr/bin/python3 -IB - <<'JD_GATE' || return 8
import os
import re
import sys

# Closed set of fields. Only compare the value captured after the exact name.
caps = (b"CapInh", b"CapPrm", b"CapEff", b"CapBnd", b"CapAmb")
ids = (b"Uid", b"Gid")
names = caps + ids + (b"NoNewPrivs",)
zero = b"0000000000000000"

def permitted(data):
    fields = {}
    for line in data.split(b"\n"):
        if not line.lstrip().lower().startswith((b"cap", b"uid", b"gid", b"nonewprivs")):
            continue
        name, sep, value = line.partition(b":")
        if not sep or name not in names or name in fields:
            return False
        required = zero if name in caps else (
            rb"61921(?:[ \t]+61921){3}" if name in ids else b"1")
        if not re.fullmatch(rb"[ \t]+" + required, value):
            return False
        fields[name] = True
    return len(fields) == len(names)

def check(ok):
    if not ok:
        raise SystemExit(8)

# Synthetic status bytes, no UID changes or capability requests.
good = {name: zero for name in caps}
good.update({b"Uid": b"61921\t61921\t61921\t61921",
             b"Gid": b"61921\t61921\t61921\t61921", b"NoNewPrivs": b"1"})
def fixture(values):
    return b"Name:\tfixture\n" + b"".join(k+b":\t"+v+b"\n" for k,v in values.items())

check(permitted(fixture(good)))
counts = [0,0,0,0,0]
def reject(group, data):
    check(not permitted(data))
    counts[group] += 1
for name in caps:
    reject(0, fixture({k:v for k,v in good.items() if k != name}))
    reject(1, fixture(good) + name + b":\t" + zero + b"\n")
    for malformed in (b"", zero[:-1], zero+b"0", zero+b" ", zero+b"\t0", b"0x"+zero, b"g"+zero[1:]):
        reject(2, fixture({**good, name: malformed}))
    for nonzero in (zero[:-1]+b"1", b"8"+zero[1:], zero[:-1]+b"f"):
        reject(3, fixture({**good, name: nonzero}))
reject(2, fixture(good)+b"CapExtra:\t"+zero+b"\n")
for name in ids + (b"NoNewPrivs",):
    reject(4, fixture({k:v for k,v in good.items() if k != name}))
    reject(4, fixture(good)+name+b":\t"+good[name]+b"\n")
    reject(4, fixture({**good, name: b"0" if name==b"NoNewPrivs" else b"61921\t0\t61921\t61921"}))
check(counts == [5,5,36,15,9])
print("GATE synthetic allow=1 missing=5 duplicate=5 malformed=36 nonzero=15 identity=9",flush=True)

# Input is always this isolated worker's kernel status, never a fixture path.
check(sys.flags.isolated and sys.dont_write_bytecode)
check(os.getresuid()==os.getresgid()==(61921,61921,61921) and not os.getgroups())
with open("/proc/self/status","rb") as status:
    check(permitted(status.read()))
print("GATE live uid=61921 gid=61921 nnp=1 caps=5 zero=5",flush=True)
JD_GATE
 echo OFFLINE_PREP_ONLY
}
rc=0
Jinit || rc=$?
echo "INIT=$rc"
[[ "$rc" == 0 ]] || exit "$rc"
