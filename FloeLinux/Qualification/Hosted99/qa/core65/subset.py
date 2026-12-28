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
assert mode in ("receive","before","follow","read","unit","runs","labels","pdf","after")
data=Path(__file__).with_name("input-110.lock").read_bytes()
assert hashlib.sha256(data).hexdigest()=="60d8e320b6f83f7b607b981b5bdaeb67eb85d3faed5cc6c9bb9d331cf6d02c63"
rows=[s.split("\t") for s in data.decode("ascii").splitlines()]
wanted={k:(h,int(n),int(m,8)) for h,n,m,k in rows}
assert len(wanted)==len(rows)==110 and sum(v[1] for v in wanted.values())==1935285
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
assert len(tests)==8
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
assert len(narrow)==13 and hashlib.sha256(pin13.encode()).hexdigest()=="a25197f83aff7589170391d916d393c5f92b9289497bdb6e4bd96d403c76f84b"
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
print("MANIFEST",mode,"base=76 overlay=18 app=94 inputs=34 driver=8 follow=13",flush=True)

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
        need["Desktop"]=("schedule_runs","schedule_panel","task_selection","task_inspector","local_reading","reading_panel")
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
    print("ORIGIN unit=1 loaded=21 gtk=0" if mode=="unit" else "ORIGIN runs=1 loaded=22 gtk=0",flush=True)

if mode not in ("follow","read","labels","pdf"):
    raise SystemExit(0)
assert Path.cwd()==app and not os.access(engine,os.W_OK)
if mode in ("follow","read"):
    app=c1
    os.chdir(app)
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
# Since ABI 1, Landlock denies cross-directory moves and hard links by
# default, even on an EXECUTE-only ruleset. Never grant execution. Only
# follow/read need REFER between siblings in their fresh synthetic TMPDIR.
refer = (1 << 13) if stage in ("follow", "read") else 0
if refer:
    assert lib.syscall(444, None, 0, 1) >= 2
rule = c.c_uint64(1 | refer)
fd = lib.syscall(444, c.byref(rule), c.sizeof(rule), 0)
assert fd >= 0
try:
    if refer:
        import struct
        scratch = root / "t"
        handle = os.open(scratch, os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW)
        try:
            st = os.fstat(handle)
            assert os.path.samestat(st, scratch.lstat()) and st.st_uid == os.geteuid()
            assert stat.S_IMODE(st.st_mode) == 0o700 and not any(scratch.iterdir())
            item = c.create_string_buffer(struct.pack("=Qi", refer, handle))
            assert lib.syscall(445, fd, 1, c.byref(item), 0) == 0
        finally:
            os.close(handle)
    assert lib.syscall(446, fd, 0) == 0
finally:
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
if refer:
    # Verify both directions at the actual boundary before loading any tests.
    import errno
    import tempfile
    assert Path(tempfile.gettempdir()) == scratch
    with tempfile.TemporaryDirectory(dir=scratch) as sample:
        inside = Path(sample)
        sibling = inside / "nested"
        sibling.mkdir()
        original = inside / "source"
        original.touch(exist_ok=False)
        moved = sibling / "moved"
        original.replace(moved)
        os.link(moved, original)
        assert moved.samefile(original) and moved.stat().st_nlink == 2
        with tempfile.TemporaryDirectory(dir=root / "h") as outside:
            edge = Path(outside) / "other"
            edge.touch(exist_ok=False)
            assert edge.stat().st_dev == original.stat().st_dev
            for src, dst in ((original, edge.with_name("out")), (edge, sibling / "in")):
                for operation in (os.rename, os.link):
                    try:
                        operation(src, dst)
                    except OSError as exc:
                        assert exc.errno == errno.EXDEV
                    else:
                        raise AssertionError("unexpected cross-boundary reference")
                    assert src.exists() and not dst.exists()
    assert not any(scratch.iterdir()) and not any((root / "h").iterdir())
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

if stage in ("labels","pdf"):
    script_name,test_class,names={"labels":["test-folder-navigation.py","Navigation",["test_open_with_distinguishes_list_preview_and_saved_copy","test_replaced_copy_requires_manual_reload_before_showing_content"]],"pdf":["test-workspace-reveal.py","Controls",["test_small_pdf_uses_file_row_guidance","test_pdf_guide_requires_matching_bytes_and_name","test_unavailable_pdf_returns_to_optional_file_action","test_failed_pdf_does_not_guide_a_stale_page"]]}[stage]
    required={"labels":["Desktop/library_panel.py","Desktop/history_panel.py","Desktop/workspace_reveal.py","Desktop/local_reading.py","Desktop/reading_panel.py","Desktop/document_preview.py"],"pdf":["Desktop/library_panel.py","Desktop/workspace_reveal.py","Desktop/local_reading.py","Desktop/reading_panel.py","Device/desktop_ops.py","Device/files.py"]}[stage]
    assert sys.executable=="/usr/bin/python3" and not any(os.environ.get(k) for k in (
        "FLOE_TEST_SHELL","FLOE_TOOL_RESULT_VECTORS","FLOE_TEST_ENGINE"))
    script=scripts/script_name
    assert all(Path(rel).stem not in sys.modules for rel in required)
    sys.path[:0]=[str(app/k) for k in ("Device","Desktop","Tools")]
    sys.argv=[str(script)]
    print("GATE",stage,"exec=none","sockets=none","nonroot caps=0",flush=True)
    try:
        loaded=runpy.run_path(str(script),run_name="offline_sample")
        assert loaded["__file__"]==str(script)
        tests=loaded[test_class]
        for method in names:
            result=Result()
            if stage == "pdf":
                count = {
                    "test_small_pdf_uses_file_row_guidance": 2,
                    "test_pdf_guide_requires_matching_bytes_and_name": 1,
                    "test_unavailable_pdf_returns_to_optional_file_action": 0,
                    "test_failed_pdf_does_not_guide_a_stale_page": 0,
                }
                run_preview(tests(method), result, count[method])
            else:
                tests(method).run(result)
            assert result.testsRun==1 and result.wasSuccessful() and not blocked
            assert not result.skipped and not result.expectedFailures and not result.unexpectedSuccesses
            assert not any(os.path.islink("/proc/self/fd/"+n) and os.readlink("/proc/self/fd/"+n).startswith("socket:")
                           for n in os.listdir("/proc/self/fd"))
            assert len(list(Path("/proc/self/task").iterdir()))==1
            print("UNIT",stage,method,"OK",flush=True)
        assert "gi" not in sys.modules and not blocked
        for rel in updated:
            mod=sys.modules.get(Path(rel).stem) if rel.endswith(".py") else None
            if mod is not None:
                assert Path(mod.__file__).resolve(strict=True)==app/rel
        for rel in required:
            assert Path(sys.modules[Path(rel).stem].__file__).resolve(strict=True)==app/rel
            print("MODULE",stage,rel,flush=True)
        print("ORIGIN",stage,"loaded="+str(len(required)),"gtk=0",flush=True)
        print("PASS",stage,"unexpected=0",flush=True)
    except Exception as exc:
        fail(type(exc).__name__,exc.__traceback__)
    raise SystemExit(0)

assert stage in ("follow","read") and app==driver/"c1"
names={"follow":["test_authority_and_receipts", "test_change_after_render_before_commit_never_publishes_stale_text", "test_concurrent_edit_retries_next_check", "test_handle_disagrees_even_when_name_still_matches", "test_link_substitution_before_open_never_reads", "test_missing_folder_allows_manual_stop_without_returning_draft", "test_no_downgrade", "test_once_and_failure", "test_parent_replaced_before_commit_keeps_prior_draft", "test_pause_then_revoke_during_reads_cannot_commit", "test_quote_embedded_header_is_part_of_one_item", "test_quote_evidence", "test_quote_multiline_preserves_next_row_and_whitespace", "test_quote_pipe_tab_and_item_limit", "test_quote_unclosed_record_cannot_restart_table", "test_readdir_entry_replaced_before_stat_never_reads", "test_rebound_folder_masks_status_and_blocks_resume_until_original_returns", "test_rebound_parent_before_open_never_reads", "test_remote_stop_after_folder_replacement", "test_resume_child_denial_before_stop", "test_resume_commit_failure_never_reports_durable_rejection", "test_resume_lost_conflict_survives_reopen_and_restoration", "test_resume_no_denial_on_authority_loss_or_uncertain_io", "test_resume_regrant_cannot_reveal_old_denial", "test_resume_stop_first_or_stale_revision_does_not_consume_id", "test_route_before_dispatch_uses_fallback_once", "test_route_lost_accepted_only_reads_receipt", "test_route_lost_refusal_never_resumes_on_unknown", "test_route_other_controls_keep_original_recovery", "test_same_name_substitution_before_open_only_valid_next_scan", "test_same_root_regrant_before_read_discards_scan", "test_scope_and_retention", "test_shared_frames", "test_stop_or_revoke_during_scan", "test_swap_during_read_consumes_only_already_open_original", "test_wire_last_authority_check_rejects", "test_wire_last_folder_check_replaces_both_response_shapes", "test_wire_scope_loss_is_not_a_missing_folder", "test_wire_sibling_and_original_return", "test_wire_unreadable_changes_even_without_checks"],"read":["test_scope","test_edit_conflicts_and_recovery","test_file_result_identity"]}[stage]
modules={"follow":["files","follow","link","models","network","quote","routes","store","tasks"],"read":["files","follow","models","network","quote","store","tasks"]}[stage]
device=app/"FloeLinux/Device"
script=app/"FloeLinux/Scripts"/("test-follow.py" if stage=="follow" else "test-device.py")
assert not set(["files","follow","link","models","network","quote","routes","store","tasks"]).intersection(sys.modules)
assert sys.executable=="/usr/bin/python3" and not any(os.environ.get(k) for k in (
    "FLOE_TEST_SHELL","FLOE_TOOL_RESULT_VECTORS","FLOE_TEST_ENGINE"))
print("GATE",stage,"exec=none sockets=none nonroot caps=0",flush=True)
try:
    sys.argv=[str(script)]
    loaded=runpy.run_path(str(script),run_name="offline_sample")
    tests=loaded["Follow" if stage=="follow" else "DeviceTests"]
    assert loaded["__file__"]==str(script) and sys.path[0]==str(device)
    if stage=="follow":
        assert unittest.defaultTestLoader.getTestCaseNames(tests)==names and len(names)==40
    else:
        assert len(names)==3
    for method in names:
        result=Result()
        tests(method).run(result)
        assert result.testsRun==1 and result.wasSuccessful() and not blocked
        assert not result.skipped and not result.expectedFailures and not result.unexpectedSuccesses
        print("UNIT",stage,method,"OK",flush=True)
    assert not set(("gi","desktop","agent","worker")).intersection(sys.modules)
    assert len(list(Path("/proc/self/task").iterdir()))==1
    actual={k:Path(v.__file__) for k,v in tuple(sys.modules.items())
            if getattr(v,"__file__",None) and Path(v.__file__).is_relative_to(app)}
    assert actual=={name:device/(name+".py") for name in modules}
    for name in modules:
        assert actual[name].resolve(strict=True)==actual[name]
        print("MODULE",stage,"Device/"+name+".py",flush=True)
    assert not blocked
    print("ORIGIN",stage,"loaded="+str(len(modules)),"gtk=0",flush=True)
    print("PASS",stage,"unexpected=0",flush=True)
except Exception as exc:
    fail(type(exc).__name__,exc.__traceback__)
