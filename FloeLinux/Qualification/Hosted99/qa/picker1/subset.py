"""Dedicated isolated Debian QA only. Assembly never imports the 101 received objects."""
import hashlib,os,runpy,stat,sys
from pathlib import Path

assert __debug__ and sys.flags.isolated and sys.dont_write_bytecode
assert sys.platform=="linux" and os.uname().machine=="x86_64"
assert os.getresuid()==os.getresgid()==(61921,)*3 and not os.getgroups()
status=Path("/proc/self/status").read_text().splitlines()
for key in ("CapInh","CapPrm","CapEff","CapBnd","CapAmb","NoNewPrivs"):
    assert [line.split(":",1)[1].strip() for line in status if line.startswith(key+":")]==[
        "1" if key=="NoNewPrivs" else "0"*16]
assert [v.split(":")[0].strip() for v in Path("/proc/net/dev").read_text().splitlines()[2:]]==["lo"]
assert not Path("/proc/net/route").read_text().splitlines()[1:]
os.umask(0o077)
mode,=sys.argv[1:]
assert mode in ("receive","before","picker","after")
data=Path(__file__).with_name("picker.lock").read_bytes()
assert hashlib.sha256(data).hexdigest()=="74b139926b32d993157750269d95b0d6fa0de56df28347f623e751e80682204a"
rows=[s.split("\t") for s in data.decode("ascii").splitlines()]
wanted={k:(h,int(n),int(m,8)) for h,n,m,k in rows}
assert len(wanted)==len(rows)==101 and sum(v[1] for v in wanted.values())==1705643
work=Path.cwd() if mode=="receive" else Path("/work")
orig=work/"before"
app=work/"app"
qa=work/"inputs"
driver=work/"driver"
dirs=(orig,qa,app,driver)

def write(p,raw,perm):
    p.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    with p.open("xb") as out:
        assert out.write(raw)==len(raw)
        out.flush()
        os.fsync(out.fileno())
    p.chmod(perm)

def verify(base,items):
    assert base.resolve(strict=True)==base
    parents={p for rel in items for p in Path(rel).parents if p!=Path(".")}
    expected={Path(f) for f in items}
    assert {p.relative_to(base) for p in base.rglob("*")}==parents|expected
    for path in parents:
        assert stat.S_ISDIR((base/path).lstat().st_mode)
    for rel,(h,n,perm) in items.items():
        f=base/rel
        st=f.lstat()
        assert f.resolve(strict=True)==f and stat.S_ISREG(st.st_mode) and st.st_nlink==1
        assert st.st_size==n and stat.S_IMODE(st.st_mode)==perm
        if mode!="receive":
            assert not os.access(f,os.W_OK)
        assert hashlib.sha256(f.read_bytes()).hexdigest()==h

if mode=="receive":
    assert work.parent.name=="rootfs" and work.name=="work" and work.resolve()==work
    assert Path("/var/tmp")==work.parents[2] and work.parents[1].name.startswith("floe-dc-")
    assert stat.S_ISFIFO(os.fstat(0).st_mode)
    assert all(p.resolve()==p and p.is_dir() and not any(p.iterdir()) for p in dirs)
    for key,(h,n,perm) in wanted.items():
        raw=sys.stdin.buffer.read(n)
        assert len(raw)==n and hashlib.sha256(raw).hexdigest()==h
        write(work/key,raw,perm)
    assert not sys.stdin.buffer.read(1)
else:
    assert os.environ["FLOE_OFFLINE_DESKTOP_QA"]=="1"
    assert work.resolve()==work and all(p.is_dir() and not os.access(p,os.W_OK) for p in dirs)
    assert not any(os.environ.get(k) for k in ("DISPLAY","WAYLAND_DISPLAY","SSH_AUTH_SOCK"))
    assert not os.access("/",os.W_OK)
    assert all(not Path(p).exists() for p in ("/root","/home","/usr/local","/run/user"))

baseline={key[7:]:v for key,v in wanted.items() if key.startswith("before/")}
inputs={key[7:]:v for key,v in wanted.items() if key.startswith("inputs/")}
assert len(baseline)==76 and len(inputs)==25 and len({v[0] for v in wanted.values()})==101
verify(orig,baseline)
verify(qa,inputs)
official={rel:(h,int(m,8)) for m,h,rel in (s.split("\t") for s in (qa/"desktop.tsv").read_text().splitlines())}
overlay=["Desktop/desktop.py", "Desktop/document_preview.py", "Desktop/history_panel.py", "Desktop/library_panel.py", "Desktop/local_reading.py", "Desktop/project_compare.py", "Desktop/reading_panel.py", "Desktop/schedule_panel.py", "Desktop/schedule_runs.py", "Desktop/task_selection.py", "Desktop/workspace_reveal.py", "Device/files.py", "Device/follow.py", "Device/host.py", "Device/network.py", "Device/quote.py", "Device/routes.py", "Device/tasks.py"]
graphics={"Desktop/FloeHolidays/ribbons.png","Desktop/FloeHolidays/ornaments.png"}
original={k for k in official if k.startswith(("Desktop/","Device/","Tools/"))}
assert len(official)==134 and len(original)==95 and graphics<=original
assert set(overlay)-original=={"Desktop/project_compare.py"}
assert set(baseline)==original-set(overlay)-graphics
assert all(official[k]==(h,p) for k,(h,n,p) in baseline.items())
updated=dict(baseline)
for name in overlay:
    h,n,perm=inputs[Path(name).name]
    assert perm==0o444 and name not in updated
    if name in original:
        assert official[name][0]!=h and official[name][1]==0o644
    updated[name]=(h,n,0o644)
assert len(updated)==94
if mode=="receive":
    for name,(_,_,perm) in updated.items():
        source=qa/Path(name).name if name in overlay else orig/name
        write(app/name,source.read_bytes(),perm)
verify(app,updated)
scripts=driver/"Scripts"
tests={k:v for k,v in inputs.items() if k.startswith("test-")}
order=["test-office-open.py","test-office-quote.py","test-unsent-drafts.py","test-conversation-move.py","test-conversation-modes.py","test-workspace-reveal.py"]
assert len(tests)==6 and set(tests)==set(order)
if mode=="receive":
    for name in tests:
        write(scripts/name,(qa/name).read_bytes(),0o444)
    for name in ("Device","Desktop","Tools"):
        (driver/name).symlink_to("../app/"+name,target_is_directory=True)
verify(scripts,tests)
assert {p.name for p in driver.iterdir()}=={"Scripts","Device","Desktop","Tools"}
for sub in ("Device","Desktop","Tools"):
    assert os.readlink(driver/sub)=="../app/"+sub and (driver/sub).resolve(strict=True)==app/sub
print("MANIFEST",mode,"base=76 overlay=18 app=94 inputs=25 driver=6 picker=1",flush=True)
if mode!="picker":
    raise SystemExit(0)
import ctypes as c
import traceback
import unittest.mock
import uuid
stage=mode
assert Path.cwd()==app and os.environ["FLOE_DISPOSABLE_QA"]=="1"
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
assert lib.syscall(446, fd, 0) == 0
os.close(fd)
# Deny new sockets, process/thread creation and exec after the isolated interpreter starts.
class I(c.Structure):
    _fields_ = [("code",c.c_ushort),("jt",c.c_ubyte),("jf",c.c_ubyte),("k",c.c_uint32)]
class P(c.Structure):
    _fields_ = [("len",c.c_ushort),("filter",c.POINTER(I))]
instructions = [
    I(0x20,0,0,4), I(0x15,1,0,0xc000003e), I(6,0,0,0x80000000),
    I(0x20,0,0,0), I(0x35,0,1,0x40000000), I(6,0,0,0x80000000),
]
for num in (41,53,56,57,58,59,322,435):
    instructions.extend([I(0x15,0,1,num),I(6,0,0,0x50001)])
instructions.append(I(6,0,0,0x7fff0000))
code = (I*len(instructions))(*instructions)
prog = P(len(code),code)
assert lib.prctl(22,2,c.byref(prog),0,0) == 0
blocked=[]
def audit(name,args):
    if name.startswith(("socket.","os.exec","os.fork","os.posix_spawn")) or name in (
        "os.system","subprocess.Popen","ctypes.dlopen","os.spawn","sqlite3.load_extension"):
        blocked.append(name)
        raise PermissionError(name)
sys.addaudithook(audit)
# Report a single bounded code location. Never serialize exceptions, arguments or paths.
_reported = False
def qa_first(kind, tb, test=None):
    global _reported
    if _reported:
        return
    _reported = True
    names = {s for s in inputs if s.startswith("test-") and s.endswith(".py")}
    allowed = {str(folder / s):s for folder in (scripts, driver/"c1/FloeLinux/Scripts") for s in names}
    helper = {str(qa/s):s for s in ("cases.py","gate.py","runs_gate.py")}
    helper["/work/control/subset.py"] = "subset.py"
    method = "none"
    owner = getattr(test, "_testMethodName", None)
    code = getattr(getattr(type(test), owner, None), "__code__", None) if type(owner) is str else None
    if code and code.co_filename in allowed and owner == code.co_name:
        method = owner
    site = fallback = tail = None
    while tb:
        code = tb.tb_frame.f_code
        path = code.co_filename
        if path in allowed:
            site = (allowed[path],tb.tb_lineno)
            if code.co_name.startswith("test_") and method == "none":
                method = code.co_name
        elif path in helper:
            fallback = (helper[path],tb.tb_lineno)
        elif path == "/usr/lib/python3.11/unittest/case.py":
            tail = ("case.py",tb.tb_lineno)
        tb = tb.tb_next
    if not (method.startswith("test_") and method.isascii() and method.isidentifier() and len(method)<=100):
        method = "none"
    if kind not in ("AssertionError","ValueError","KeyError","TimeoutError","RuntimeError","PermissionError",
                    "TypeError","AttributeError","IndexError","FileNotFoundError","OSError","OperationalError"):
        kind = "Exception"
    print("FIRST", mode, kind, method, *(site or fallback or ("none",0)), *(tail or ()), flush=True)

def fail(kind,tb,test=None):
    qa_first(kind,tb,test)
    raise SystemExit(81)
class Result(unittest.TestResult):
    failfast=True
    def addError(self,test,err):
        fail(err[0].__name__,err[2],test)
    addFailure=addError
    def addSubTest(self,test,subtest,err):
        if err:
            self.addError(test,err)
        p=subtest.params
        assert set(p)=={"preview","event"} and type(p["preview"]) is bool
        tag=("preview" if p["preview"] else "list")+"_"+p["event"]
        assert tag==expected[len(completed)]
        completed.append(tag)
        print("UNIT",stage,tag,"OK",flush=True)

def run_preview(case, result, expected):
    # These previews do not exercise Move or Rename. Real, writable samples
    # can trigger the optional libc probe. Model a missing renameat2 only at
    # its capability check. Never load a library or substitute a file action.
    import errno
    import transfer_panel
    import workspace_transfer
    for module in (transfer_panel, workspace_transfer):
        assert Path(module.__file__).resolve(strict=True) == app/"Desktop"/(module.__name__+".py")
    assert transfer_panel.workspace_transfer is workspace_transfer
    original = workspace_transfer._exclusive
    probes = 0

    def unavailable():
        nonlocal probes
        assert sys._getframe(1).f_code is transfer_panel.supported.__code__
        probes += 1
        raise OSError(errno.ENOSYS, "renameat2")

    with unittest.mock.patch.object(workspace_transfer, "_exclusive", unavailable):
        case.run(result)
    assert workspace_transfer._exclusive is original
    assert probes == expected

required=["Desktop/workspace_reveal.py","Desktop/library_panel.py","Desktop/local_reading.py","Desktop/document_preview.py","Desktop/attachment_selection.py","Desktop/unsent_drafts.py","Device/store.py","Device/files.py","Device/desktop_ops.py","Device/host.py","Device/agent.py","Device/workbench.py"]
expected=["list_cancel","list_aba","list_close","list_current","preview_cancel","preview_aba","preview_close","preview_current"]
completed=[]
seen=[]
def script_origin(event,args):
    if event=="exec":
        file=Path(args[0].co_filename)
        if file.name.startswith("test-") or file.is_relative_to(scripts):
            assert file==scripts/order[len(seen)] and file.resolve(strict=True)==file
            seen.append(file.name)
sys.addaudithook(script_origin)
assert sys.executable=="/usr/bin/python3" and not any(os.environ.get(k) for k in (
    "FLOE_TEST_SHELL","FLOE_TOOL_RESULT_VECTORS","FLOE_TEST_ENGINE"))
script=scripts/order[0]
assert all(Path(rel).stem not in sys.modules for rel in required)
sys.path[:0]=[str(app/k) for k in ("Device","Desktop","Tools")]
sys.argv=[str(script)]
print("GATE",stage,"exec=none","sockets=none","nonroot caps=0",flush=True)
try:
    loaded=runpy.run_path(str(script),run_name="offline_sample")
    assert loaded["__file__"]==str(script) and seen==order[:5]
    result=Result()
    run_preview(loaded["Handoff"]("test_picker_expires_before_gio_handoff"), result, 4)
    assert result.testsRun==1 and result.wasSuccessful() and not blocked
    assert not result.skipped and not result.expectedFailures and not result.unexpectedSuccesses
    assert seen==order and completed==expected
    assert not any(os.path.islink("/proc/self/fd/"+n) and os.readlink("/proc/self/fd/"+n).startswith("socket:")
                   for n in os.listdir("/proc/self/fd"))
    assert len(list(Path("/proc/self/task").iterdir()))==1
    assert "gi" not in sys.modules and not blocked
    for rel in updated:
        mod=sys.modules.get(Path(rel).stem) if rel.endswith(".py") else None
        if mod is not None:
            assert Path(mod.__file__).resolve(strict=True)==app/rel
    for rel in required:
        assert Path(sys.modules[Path(rel).stem].__file__).resolve(strict=True)==app/rel
        print("MODULE",stage,rel,flush=True)
    print("ORIGIN",stage,"scripts=6 required="+str(len(required)),"gtk=0",flush=True)
    print("PASS",stage,"unexpected=0",flush=True)
except Exception as exc:
    fail(type(exc).__name__,exc.__traceback__)
