"""Dedicated isolated Debian QA only. Assembly never imports the 110 received objects."""
import ast,hashlib,os,runpy,stat,sys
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
assert mode in ("receive","before","unit","runs","after")
data=Path(__file__).with_name("input-110.lock").read_bytes()
assert hashlib.sha256(data).hexdigest()=="ab055809b38bbff5660a45e873b71e753ae52e0b37e3fc49e82ec662b89b0779"
rows=[s.split("\t") for s in data.decode("ascii").splitlines()]
wanted={k:(h,int(n),int(m,8)) for h,n,m,k in rows}
assert len(wanted)==len(rows)==110 and sum(v[1] for v in wanted.values())==1941648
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
assert len(baseline)==76 and len(inputs)==34 and len({v[0] for v in wanted.values()})==110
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
tests={k:v for k,v in inputs.items() if k.startswith("test-") and k not in ("test-device.py","test-follow.py")}
assert len(tests)==9
if mode=="receive":
    for name in tests:
        write(scripts/name,(qa/name).read_bytes(),0o444)
    for name in ("Device","Desktop","Tools"):
        (driver/name).symlink_to("../app/"+name,target_is_directory=True)
verify(scripts,tests)
c1=driver/"c1"
narrow={}
for rel in ["FloeLinux/Device/files.py","FloeLinux/Device/follow.py","FloeLinux/Device/quote.py","FloeLinux/Scripts/test-follow.py","docs/vectors/device-network-v2/follow.json","FloeLinux/Device/tasks.py","FloeLinux/Device/store.py","FloeLinux/Device/network.py","FloeLinux/Device/link.py","FloeLinux/Device/routes.py","FloeLinux/Device/models.py","FloeLinux/Scripts/test-device.py","docs/vectors/device-network-v2/tasks.json"]:
    if rel.startswith("FloeLinux/Device/"):
        key=rel.removeprefix("FloeLinux/")
        h,n,_=updated[key]
        source=app/key
    else:
        key=rel.removeprefix("FloeLinux/Scripts/")
        h,n,_=inputs[key]
        source=qa/key
    narrow[rel]=(h,n,0o444)
    if mode=="receive":
        write(c1/rel,source.read_bytes(),0o444)
pin13="".join(f"{h}\t{n}\t0444\tapp/{rel}\n" for rel,(h,n,_) in narrow.items())
assert len(narrow)==13 and hashlib.sha256(pin13.encode()).hexdigest()=="88469cb6e629a54654de5719606b9bc90e1ee6997491e6dbebec3b3d947d55f4"
verify(c1,narrow)
nodes=[n.value for n in ast.parse((scripts/"test-conversation-modes.py").read_text()).body
       if isinstance(n,ast.Assign) and len(n.targets)==1 and isinstance(n.targets[0],ast.Name) and n.targets[0].id=="ENGINE"]
assert len(nodes)==1 and type(ast.literal_eval(nodes[0])) is str
fixture=("#!/usr/bin/env python3\n"+ast.literal_eval(nodes[0])).encode()
engine=driver/"synthetic"
if mode=="receive":
    write(engine,fixture,0o500)
assert engine.resolve(strict=True)==engine and engine.read_bytes()==fixture
assert stat.S_IMODE(engine.stat().st_mode)==0o500 and engine.stat().st_nlink==1
assert {p.name for p in driver.iterdir()}=={"c1","Scripts","synthetic","Device","Desktop","Tools"}
for sub in ("Device","Desktop","Tools"):
    assert os.readlink(driver/sub)=="../app/"+sub and (driver/sub).resolve(strict=True)==app/sub
print("MANIFEST",mode,"base=76 overlay=18 app=94 inputs=34 driver=9 follow=13",flush=True)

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

if mode in ("unit","runs"):
    assert Path.cwd()==app and not os.access(engine,os.W_OK)
    assert not any(name in sys.modules for name in ("desktop","tasks","store","agent","gi"))
    sys.path[:0]=[str(app/k) for k in ("Device","Desktop","Tools")]
    entry=qa/("gate.py" if mode=="unit" else "runs_gate.py")
    # The historic gate prepends inputs for run_path. Never import a product from it.
    sys.path_importer_cache[str(qa)]=None
    sys.argv=[str(entry),mode]
    runpy.run_path(str(entry),run_name="__main__",init_globals={"qa_first":qa_first})
    assert "gi" not in sys.modules
    need={"Device":("agent","tasks","files","conversation_mode","continuation","desktop_ops","host","store","link","models","workbench","task_schedule","follow","network","routes","quote"),
          "Desktop":("desktop","schedule_runs","schedule_panel","task_selection","task_inspector")}
    if mode=="runs":
        need["Desktop"]=("desktop","schedule_runs","schedule_panel","task_selection","task_inspector","local_reading","reading_panel")
    for group,names in need.items():
        for name in names:
            assert Path(sys.modules[name].__file__).resolve(strict=True)==app/group/(name+".py")
            print("MODULE" if mode=="unit" else "MODULE runs",group+"/"+name+".py",flush=True)
    for name in updated:
        if not name.endswith(".py"):
            continue
        mod=sys.modules.get(Path(name).stem)
        if mod is not None:
            assert Path(mod.__file__).resolve(strict=True)==app/name
    print("ORIGIN unit=1 loaded=21 gtk=0" if mode=="unit" else "ORIGIN runs=1 loaded=23 gtk=0",flush=True)

assert mode in ("receive","before","unit","runs","after")
