# Disposable Runs-only derivative of offline desktop QA fixture. Never accept the device stage.
import ctypes as c
import hashlib
import os
import platform
from pathlib import Path
import runpy
import stat
import sys
import traceback

app, qa = Path("/work/app"), Path("/work/inputs")
stage = sys.argv[1]
assert __debug__ and sys.flags.isolated and sys.dont_write_bytecode
assert stage == "runs" and sys.platform == "linux" and platform.machine() == "x86_64"
assert os.getuid() == os.geteuid() != 0 and Path.cwd() == app
assert os.environ.get("FLOE_OFFLINE_DESKTOP_QA") == "1"
root = Path("/work/lab") / stage
for key, dirname in zip(("HOME","TMPDIR","XDG_DATA_HOME","XDG_CONFIG_HOME","XDG_CACHE_HOME","XDG_RUNTIME_DIR"), "htdckr"):
    p = Path(os.environ[key])
    assert p == root / dirname and p.resolve() == p and p.is_dir()
    assert p.stat().st_uid == os.geteuid() and stat.S_IMODE(p.stat().st_mode) == 0o700
    assert not any(p.iterdir())
state = dict(x.split(":",1) for x in Path("/proc/self/status").read_text().splitlines() if ":" in x)
assert int(state["NoNewPrivs"]) == 1 and all(int(state[k],16)==0 for k in ("CapEff","CapBnd","CapPrm"))
assert [l.split(":")[0].strip() for l in Path("/proc/net/dev").read_text().splitlines()[2:]] == ["lo"]
assert len(list(Path("/proc/self/task").iterdir())) == 1
assert not os.access(app, os.W_OK) and not os.access(qa, os.W_OK)
assert not any(os.path.islink("/proc/self/fd/"+n) and os.readlink("/proc/self/fd/"+n).startswith("socket:")
               for n in os.listdir("/proc/self/fd"))
assert not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY")
lib = c.CDLL(None, use_errno=True)
rule = c.c_uint64(1)
fd = lib.syscall(444, c.byref(rule), c.sizeof(rule), 0)
assert fd >= 0
if stage=="runs":
    import struct
    for target in (Path(sys.executable),Path("/usr/bin/env"),Path("/work/driver/synthetic"),
                   Path("/lib64/ld-linux-x86-64.so.2")):
        target=target.resolve(strict=True)
        assert target.is_file() and not os.access(target,os.W_OK)
        handle=os.open(target,os.O_PATH|os.O_CLOEXEC)
        rule_path=c.create_string_buffer(struct.pack("=Qi",1,handle))
        assert lib.syscall(445,fd,1,c.byref(rule_path),0)==0
        os.close(handle)
assert lib.syscall(446, fd, 0) == 0
os.close(fd)
# Additional socket filter, fail closed on wrong ABI. No IP. The audit hook also disallows AF_UNIX binds and connects.
class I(c.Structure):
    _fields_ = [("code",c.c_ushort),("jt",c.c_ubyte),("jf",c.c_ubyte),("k",c.c_uint32)]
class P(c.Structure):
    _fields_ = [("len",c.c_ushort),("filter",c.POINTER(I))]
instructions = [
    I(0x20,0,0,4), I(0x15,1,0,0xc000003e), I(6,0,0,0x80000000),
    I(0x20,0,0,0), I(0x35,0,1,0x40000000), I(6,0,0,0x80000000),
    I(0x15,2,0,41), I(0x15,1,0,53), I(6,0,0,0x7fff0000),
    I(0x20,0,0,16), I(0x15,1,0,1), I(6,0,0,0x50001), I(6,0,0,0x7fff0000)]
code = (I*len(instructions))(*instructions)
prog = P(len(code),code)
assert lib.prctl(22,2,c.byref(prog),0,0) == 0
blocked = []
children_started=[]
remaining=0
def audit(name, args):
    global remaining
    if name=="subprocess.Popen" and stage=="runs" and remaining > 0:
        exe,argv,cwd,env=args
        if (exe==sys.executable and len(argv)==5 and argv[:2]==[sys.executable,"-IB"]
                and Path(argv[2]).resolve()==app/"Device/child.py"
                and argv[3:]==[str(os.getpid()),"/work/driver/synthetic"]
                and Path(cwd).resolve().is_relative_to(root/"t")
                and env==dict(PATH="/usr/bin:/bin",HOME=cwd,LANG="C.UTF-8",TMPDIR=cwd)):
            remaining-=1
            children_started.append(True)
            return
    if name in ("socket.connect","socket.bind","socket.getaddrinfo","socket.gethostbyname",
                "subprocess.Popen","os.exec","os.posix_spawn","os.system","os.fork","os.forkpty"):
        blocked.append(name)
        raise RuntimeError("unexpected external operation")
sys.addaudithook(audit)
print("GATE",stage,"exec=fixture","sockets=unix nonroot caps=0",flush=True)
assert all(not (app/"Desktop"/n).is_symlink() and (app/"Desktop"/n).read_bytes()==(qa/n).read_bytes()
           for n in ("schedule_runs.py","schedule_panel.py","task_selection.py"))
driver=Path("/work/driver")
scripts=driver/"Scripts"
assert not os.access(driver,os.W_OK)
for part in ("Device","Desktop","Tools"):
    assert (driver/part).resolve(strict=True)==app/part
for source in scripts.glob("*.py"):
    assert source.read_bytes()==(qa/source.name).read_bytes()
sys.path.insert(0,str(app/"Tools"))
sys.argv=["case"]
try:
    import unittest
    ns=runpy.run_path(str(scripts/"test-schedule-runs.py"))
    class Runs(ns["Runs"]):
        def run_one(self,t,value):
            # Schedule.setUp starts its first task before it returns.
            script=driver/"synthetic"
            assert self.worker.engine==self.engine and self.engine.read_bytes()==script.read_bytes()
            self.worker.engine=script
            return super().run_one(t,value)

    class Stop(unittest.TestResult):
        def addError(self,test,err):
            print("FIRST",test._testMethodName,err[0].__name__,
                  [(Path(f.filename).name,f.lineno) for f in traceback.extract_tb(err[2])],flush=True)
            super().addError(test,err)
        def addFailure(self,test,err):
            self.addError(test,err)

    for case,budget in (
        ("test_empty_failure_reopens_without_follow_or_resume",1),
        ("test_unknown_effect_precedes_text_and_known_reason",1),
        ("test_interruption_untrusted_reason_and_completed_control",2),
        ("test_partial_failure_back_late_and_revoked",1),
        ("test_identical_reply_a_b_a_late_poll_cannot_own_reopened_a",2),
    ):
        assert not blocked and remaining==0
        prior=len(children_started)
        remaining=budget
        result=Stop()
        result.failfast=True
        Runs(case).run(result)
        assert result.testsRun==1 and result.wasSuccessful() and not result.skipped and not result.expectedFailures
        assert not blocked and remaining==0 and len(children_started)==prior+budget
        print("UNIT runs",case,"OK",flush=True)
    assert len(children_started)==7 and not blocked
    print("TRACE runs=5 child=1/1/2/1/2 bind=0 aba_list=8 aba_fence=3 dispatch_on_view=0",flush=True)
    print("PASS runs unexpected=0",flush=True)
except BaseException as exc:
    print("FIRST",type(exc).__name__,[(Path(f.filename).name,f.lineno) for f in traceback.extract_tb(exc.__traceback__)],flush=True)
    raise SystemExit(81) from None
