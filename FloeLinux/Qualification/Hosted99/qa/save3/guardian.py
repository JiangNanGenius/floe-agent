"""Fixed private intake guardian. Invoked by the verified owner controller, never from stdin."""
import ctypes
import hashlib
import os
from pathlib import Path
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

BOOT = b"""925b854d9734219d16324f2112125dd1d671b5f7a5e611bc696bade1ccbf3b42	727	runD
23468352c29fe0c7b594de602ec353b143328b46726dd7bff6f5894e190bbe9f	2110	dropD.py
c646e343ffdb5e1b248dd8f46316d1f2ef3e45e80b8785072773182a088714a8	1122	isolateD
2ca1e385b870296bc776e3968b92527456d239645681bf2bb99f4077566afb2b	2133	probe.py
c24f8cab32432c2aac6029cc9717bf034f88b4c4bd0b052e7cb0d3120f80040b	4668	sysroot.py
f2124c076ab40abe77f0dde41ecc83394ee54b792e3d9c5ebbc3ae229aaa1702	1721	receive.py
bbcf77d1b644000858ceae40c611fdf007d43d7eaa917366ef4b1c5d3bb4333a	1079	lane.sh
e4c7e33a5112654af1908900f2fb821f8560e7f8600a1cbb10815afd28adfce7	11167	subset.py
743a42e62c407576de5e3b2392f51881c62432074bd247bd4e22057fc7991932	10066	input-96.lock
d059413ee9acb178ac6a7a58611adbadb6f641dedb1669008ec92698b6e3113b	2393	unit.sh
d25412fed6a9eeabebe15c5410eabf1c765dfd544d0d0e2f1cf24510a1d77f1d	3342	ctrl/precheck.sh
a05d841da0722c693bd6878ae332f9307016c43646c04b3624e9bb85f9f9b0e6	440	ctrl/compare.guard
cc22bc25f41208ba8a92b8ab6c5a482224bca52b57c07509780e039d7fdaca16	754	wrap.sha256
"""
PIN = "1bef9addb04e81d603170436b6f5d16e89e6920be1f6100dab5cc7aae5b84681"
TOP = Path("/var/tmp")
PROC = Path("/proc")
UID = 61921
CLOCK = time.monotonic
STOP = False
OWNER = os.getppid()
SELF = os.getpid()

def need(ok):
    if not ok:
        raise RuntimeError()

def stopped(*_):
    global STOP
    STOP = True

def notify(line):
    try:
        out=(line+"\n").encode("ascii")
        if os.write(2,out)!=len(out):
            stopped()
    except OSError:
        stopped()

def pdeath():
    # The namespace leader dies with unshare. Never signal by process name.
    if ctypes.CDLL(None).prctl(1,signal.SIGKILL,0,0,0) or os.getppid()!=SELF:
        os._exit(92)

def healthy(initial=False):
    need(not STOP and os.getppid()==OWNER and CLOCK()<END)
    info=os.statvfs(TOP)
    mem=int((PROC/"meminfo").read_text().split("MemAvailable:")[1].split()[0])
    free=info.f_bavail*info.f_frsize//1024
    need(mem>=(2097152 if initial else 420000) and free>=(10485760 if initial else 4194304))

def same():
    st=ROOT.lstat()
    need(os.path.samestat(st,BOUND) and stat.S_ISDIR(st.st_mode))
    need(st.st_uid==st.st_gid==0 and stat.S_IMODE(st.st_mode) in (0o700,0o711))
    need(ROOT.parent==TOP and ROOT.resolve(strict=True)==ROOT and re.fullmatch("floe-dc-unit-[a-z0-9_]{8}",ROOT.name))

def quiet():
    same()
    pattern=str(ROOT)
    for p in PROC.iterdir():
        if not p.name.isdigit() or p.name==str(SELF):
            continue
        try:
            ids=next(v for v in (p/"status").read_text().splitlines() if v.startswith("Uid:"))
            need(str(UID) not in ids.split()[1:])
            for item in (p/"cwd",p/"root",p/"exe",*(p/"fd").iterdir()):
                try:
                    where=os.readlink(item)
                except FileNotFoundError:
                    continue
                need(not (where==pattern or where.startswith(pattern+"/") or where.startswith(pattern+" (deleted)")))
            with (p/"maps").open(errors="replace") as src:
                need(not any(pattern in line for line in src))
            with (p/"mountinfo").open(errors="replace") as src:
                need(not any(pattern in line for line in src))
        except (FileNotFoundError, ProcessLookupError):
            need(not p.exists() or not (p/"mountinfo").exists() or not (p/"fd").exists())
    need(not any(pattern in line for line in (PROC/"self/mountinfo").read_text().splitlines()))

def intake():
    need(hashlib.sha256(BOOT).hexdigest()==PIN)
    rows=[line.split("\t") for line in BOOT.decode("ascii").splitlines()]
    need(len(rows)==13 and sum(int(r[1]) for r in rows)==41722)
    last=CLOCK()
    os.set_blocking(0,False)
    for h,n,path in rows:
        f=ROOT/path
        need(not Path(path).is_absolute() and ".." not in f.parts)
        f.parent.mkdir(parents=True,mode=0o700,exist_ok=True)
        with f.open("xb",buffering=0) as dst:
            left=int(n)
            while left:
                healthy()
                need(CLOCK()-last<90)
                if not select.select([0],[],[],1)[0]:
                    continue
                raw=os.read(0,min(left,65536))
                need(raw and dst.write(raw)==len(raw))
                left-=len(raw)
                last=CLOCK()
            os.fsync(dst.fileno())
        need(hashlib.sha256(f.read_bytes()).hexdigest()==h)
        f.chmod(0o444)
    for f in ROOT.rglob("*"):
        if f.is_dir():
            f.chmod(0o555)
    for name in ("dl","rootfs"):
        f=ROOT/name
        f.mkdir(mode=0o700)
        os.chown(f,UID,UID)
    ROOT.chmod(0o711)
    same()

def run():
    quiet()
    intake()
    healthy(True)
    env={"PATH":"/usr/sbin:/usr/bin:/sbin:/bin","LC_ALL":"C","HOME":"/"}
    # No shell reads fd 0. Both external fds are passed only to the two data stages.
    proc=subprocess.Popen(["/usr/bin/unshare","--mount","--pid","--fork","--kill-child=KILL",
        "--net","--ipc","--uts","--mount-proc","/bin/bash","--noprofile","--norc","./lane.sh"],
        cwd=ROOT,env=env,close_fds=True,preexec_fn=pdeath,stderr=subprocess.PIPE)
    stage=0
    portion=0
    try:
        buf=b""
        previous=CLOCK()
        allowed=210
        order=["GATE_OK","PROBE_OK","INPUT_OK","DONE"]
        syscopy=False
        while True:
            healthy()
            need(CLOCK()-previous<allowed)
            poll=select.poll()
            poll.register(1,select.POLLERR|select.POLLHUP)
            need(not poll.poll(0))
            if not select.select([proc.stderr],[],[],1)[0]:
                continue
            chunk=os.read(proc.stderr.fileno(),4096)
            if not chunk:
                break
            buf+=chunk
            need(len(buf)<16384)
            while b"\n" in buf:
                line,buf=buf.split(b"\n",1)
                msg=line.decode("ascii",errors="replace")
                if msg in order:
                    need(stage<len(order) and msg==order[stage])
                    if stage==1:
                        need(syscopy)
                    if stage==2:
                        need(portion==25)
                    stage+=1
                    previous=CLOCK()
                    allowed=90 if stage==2 else 200
                    notify(msg)
                elif re.fullmatch("SYSROOT count=[0-9]+ bytes=[0-9]+ sha256=[0-9a-f]{64}",msg):
                    need(stage==1 and not syscopy)
                    syscopy=True
                    notify(msg)
                elif msg.startswith("CHUNK "):
                    need(stage==2 and msg=="CHUNK "+str(portion+1))
                    portion+=1
                    need(portion<=25)
                    previous=CLOCK()
                    if portion%10==0 or portion==25:
                        notify(msg)
                elif msg in ("probe status=0","unit status=0"):
                    need(stage==(1 if msg.startswith("probe") else 3))
                elif msg.startswith(("TRACE ","UNIT ","GATE ","PASS ","MODULE ","ORIGIN ","MANIFEST ","FIRST ","STOP ")):
                    need(stage==3 and len(msg)<1024 and msg.isascii() and msg.isprintable())
                    notify(msg)
                else:
                    # Keep a safe fault location only.
                    trace=re.fullmatch(r'  File "([^"]+)", line ([0-9]+), in .*',msg)
                    if trace and Path(trace[1]).name in ("sysroot.py","receive.py","probe.py","dropD.py","subset.py"):
                        notify("FAULT "+Path(trace[1]).name+" "+trace[2])
        need(proc.wait(timeout=12)==0 and not buf and stage==len(order))
    finally:
        if stage!=len(order) or proc.returncode!=0:
            notify("INCOMPLETE stage=%d chunks=%d"%(stage,portion))
        proc.stderr.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=12)

def retire():
    # No traversal through links, unowned roots or anything still in use.
    same()
    until=CLOCK()+12
    while True:
        try:
            while True:
                try:
                    pid,_=os.waitpid(-1,os.WNOHANG)
                except ChildProcessError:
                    break
                need(pid>0)
            quiet()
            break
        except (OSError,RuntimeError):
            if CLOCK()>=until:
                raise
            time.sleep(.2)
    need(shutil.rmtree.avoids_symlink_attacks)
    fd=os.open(TOP,os.O_DIRECTORY|os.O_NOFOLLOW|os.O_RDONLY)
    try:
        same()
        need(os.path.samestat(os.stat(ROOT.name,dir_fd=fd,follow_symlinks=False),BOUND))
        shutil.rmtree(ROOT.name,dir_fd=fd)
        need(not os.path.lexists(ROOT))
    finally:
        os.close(fd)
    need(not any(str(ROOT) in line for line in (PROC/"self/mountinfo").read_text().splitlines()))
    for p in PROC.iterdir():
        if p.name.isdigit():
            try:
                need(str(UID) not in next(v for v in (p/"status").read_text().splitlines() if v.startswith("Uid:")).split()[1:])
            except (FileNotFoundError,ProcessLookupError):
                pass
    info=os.statvfs(TOP)
    notify("CLEAN root=absent refs=0 mounts=0 workers=0 freeKiB="+str(info.f_bavail*info.f_frsize//1024))

def main():
    global END,ROOT,BOUND
    need(os.geteuid()==0 and sys.flags.isolated and sys.dont_write_bytecode and OWNER>1)
    need(all(not os.isatty(f) for f in (0,1,2)) and Path.cwd()==Path("/"))
    need(TOP==TOP.resolve(strict=True) and TOP.stat().st_uid==0)
    os.umask(0o077)
    for sig in (signal.SIGHUP,signal.SIGINT,signal.SIGTERM):
        signal.signal(sig,stopped)
    signal.signal(signal.SIGPIPE,signal.SIG_IGN)
    os.set_blocking(2,False)
    END=CLOCK()+10800
    healthy(True)
    need(not any(TOP.glob("floe-dc-*")))
    # Linux PR_SET_CHILD_SUBREAPER. Reap only the descendants of this fixed invocation.
    need(ctypes.CDLL(None).prctl(36,1,0,0,0)==0)
    ROOT=Path(tempfile.mkdtemp(prefix="floe-dc-unit-",dir=TOP))
    BOUND=ROOT.lstat()
    try:
        notify("BOUND_ROOT "+ROOT.name+" "+str(BOUND.st_dev)+" "+str(BOUND.st_ino))
        run()
    finally:
        try:
            retire()
        except BaseException:
            notify("CLEAN_PENDING")
            raise

if __name__=="__main__":
    try:
        main()
    except BaseException as exc:
        notify("STOP "+type(exc).__name__)
        raise SystemExit(70) from None
