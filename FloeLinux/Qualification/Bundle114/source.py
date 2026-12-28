"""Recover only locked inputs from the two public trees and the released archives."""
import hashlib, io, os, posixpath, re, subprocess, sys, tarfile
from pathlib import Path

suite = Path("/suite")
ref, tree = "441baa7a97705385ba44dd90a9cf30e7f349c7fe", "6510bfcb31bdf4c656517da0383c8e0dc2711525"
tip, = sys.argv[1:]
assert __debug__ and sys.flags.isolated and os.getuid() == os.getgid() == 61921
assert re.fullmatch("[0-9a-f]{40}",tip) and Path.cwd() == Path(os.environ["W"])/"inputs"
os.environ.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                  GIT_TERMINAL_PROMPT="0", GIT_NO_REPLACE_OBJECTS="1")
def sha(data):
    return hashlib.sha256(data).hexdigest()
def git(*args, data=None):
    return subprocess.run(["git","--git-dir=public.git","-c","protocol.version=2",
                           "-c","credential.helper=","-c","fetch.fsckObjects=true",*args],
                          input=data, check=True, stdout=subprocess.PIPE).stdout
def index(commit):
    out = {}
    for record in git("ls-tree","-rz",commit).split(b"\0"):
        if not record:
            continue
        header, path = record.split(b"\t",1)
        mode, kind, oid = header.decode().split()
        if kind == "blob":
            out[os.fsdecode(path)] = (mode,oid)
    return out

selection = (suite/"check/repo.tsv").read_bytes() + (suite/"inputs.tsv").read_bytes()
assert sha(selection) == "a4325fc160c86087d23bf3a072770faea57409cb1a88276a481da02f55d19897"
rows = [s.split("\t") for s in selection.decode().splitlines()]
plan = [s.split("\t") for s in (suite/"plan.tsv").read_text().splitlines()[1:]]
assert len(rows)==len({r[2] for r in rows})==2014 and len(plan)==35
assert len({r[3] for r in plan})==35 and sum(r[0]=="A" for r in plan)==3
changes = {p:(op,m,h) for op,m,h,p in plan}
git("init","-q","--bare")
git("remote","add","origin","https://github.com/JiangNanGenius/floe-agent.git")
git("config","remote.origin.promisor","true")
git("config","remote.origin.partialclonefilter","blob:none")
git("fetch","--no-tags","--depth=1","--filter=blob:none","origin",ref,tip)
assert git("rev-parse",ref+"^{tree}").decode().strip()==tree
assert [x for x in git("cat-file","commit",tip).split(b"\n\n",1)[0].splitlines()
        if x.startswith(b"parent ")] == [b"parent fe04ebadb459baf8b1452118905d99f6bba67ea2"]
old, now = index(ref), index(tip)
need = {}
taken = set()
for mode,h,name in rows[:1994]:
    assert name.startswith("repo/")
    p = name[5:]
    if p in changes:
        op,m,digest = changes[p]
        assert (m,digest)==(mode,h) and ((op=="A" and p not in old) or (op=="M" and old[p][0]==m))
        snap = "FloeLinux/Qualification/Hosted99/snapshot/"+p
        if p=="FloeLinux/Desktop/schedule_panel.py":
            assert now[snap]==(mode,"f41dab1bb2d6a600009cf0e0beb4a9c9c7c0f776")
            assert now["FloeLinux/Qualification/Bundle114/delta/"+p]==(mode,"68e490cb3101f99106f417103c4b880c2bd8dd7d")
            taken.add(p)
        elif snap in now:
            assert now[snap][0] == mode
            need[name] = now[snap][1]
        else:
            taken.add(p)
    else:
        assert old[p][0] == mode
        need[name] = old[p][1]
assert len(taken)==8 and len(need)==1986
oids = sorted(set(need.values()))
blobs = {}
for start in range(0,len(oids),256):
    batch=oids[start:start+256]
    wire=("\n".join(batch)+"\n").encode("ascii")
    git("-c","fetch.negotiationAlgorithm=noop","fetch","--no-tags","--no-write-fetch-head",
        "--no-recurse-submodules","--no-auto-maintenance","--stdin","origin",data=wire)
    stream=io.BytesIO(git("cat-file","--batch",data=wire))
    for oid in batch:
        actual,kind,length=stream.readline().decode().split()
        assert actual==oid and kind=="blob" and 0<=int(length)<=128*1024**2
        body=stream.read(int(length))
        assert stream.read(1)==b"\n" and len(body)==int(length)
        blobs[oid]=body
    assert not stream.read(1)
print("PUBLIC_SOURCE base=1959 snapshot=27 delta=8",flush=True)
def payload(name):
    if name in need:
        return blobs[need[name]]
    if name.startswith("repo/"):
        assert name[5:] in taken
        return (suite/"delta"/name[5:]).read_bytes()
    if name.startswith("prior/"):
        leaf=name[6:]
        assert re.fullmatch(r"floe-linux-(desktop|cli)-1\.1\.3-x86_64\.tar\.gz(\.sha256)?",leaf)
        url="https://github.com/JiangNanGenius/floe-agent/releases/download/floe-linux-v1.1.3/"+leaf
        return subprocess.run(["curl","-q","--retry","3","--max-filesize","67108864","-fsSL",
                               "--proto","=https","--proto-redir","=https","--connect-timeout","20",
                               "--max-time","300",url],stdout=subprocess.PIPE,check=True).stdout
    if name=="check/full.sha256":
        return "".join(h+"  "+n[5:]+"\n" for m,h,n in rows[:1994] if m!="120000").encode()
    if name=="check/expected-input.sha256":
        return "".join(h+"  "+p+"\n" for op,m,h,p in plan).encode()
    assert name.startswith(("check/","qa/"))
    return (suite/name).read_bytes()
out=Path("transfer.tgz")
with tarfile.open(out,"x:gz",compresslevel=2) as tar:
    for mode,h,name in rows:
        assert name==str(Path(name)) and not Path(name).is_absolute() and ".." not in Path(name).parts
        b=payload(name)
        assert sha(b)==h
        f=tarfile.TarInfo(name)
        if mode=="120000":
            f.type=tarfile.SYMTYPE
            f.mode=0o777
            f.linkname=b.decode()
            resolved=posixpath.normpath(posixpath.join(posixpath.dirname(name),f.linkname))
            assert resolved in need and resolved.startswith("repo/")
            tar.addfile(f)
        else:
            assert mode in ("100644","100755")
            f.mode=int(mode[-3:],8)
            f.size=len(b)
            tar.addfile(f,io.BytesIO(b))
print("SOURCE_VERIFIED repo=1994 qa=10 released=4 checks=6",flush=True)
