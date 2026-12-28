# Private Xvfb only, launched from gate.py. No service, provider, tool lookup or network.
import ctypes as c
import hashlib
import importlib
import json
import os
from pathlib import Path
import runpy
import sys
import traceback
from types import SimpleNamespace as NS

assert language in ("zh","en") and sys.platform=="linux" and os.geteuid()!=0
app=Path("/work/unpack/floe-linux-desktop-1.1.4-x86_64")
assert app==Path.cwd() and os.environ["FLOE_XVFB_QA"]=="1"
sys.path[:0]=[str(app/x) for x in ("Desktop","Device","Tools")]
import toolbox_panel as panels
import socket,time,tasks,host,schedule_runs
from store import now,uid,Reject
import gi
gi.require_version("Gtk","4.0")
gi.require_version("Gdk","4.0")
gi.require_version("GdkX11","4.0")
gi.require_version("GdkPixbuf","2.0")
from gi.repository import GLib, Gtk, GdkPixbuf, GdkX11
import desktop as ui
import workbench as wb
import desktop_ops
import workspace_reveal as reveal
import toolbox_timer
import toolbox_calculator

assert Path(panels.__file__).resolve()==app/"Desktop/toolbox_panel.py"
assert Path(ui.__file__).resolve()==app/"Desktop/desktop.py"
assert ui.Window.call.__globals__ is vars(ui)
unexpected=[]
def forbidden(*a,**kw):
    unexpected.append(True)
    raise AssertionError("unexpected operation")

# No optional capability probe or application hand-off, including constructor-time probes.
panels.tools.has_qr=lambda:False
panels.toolbox_serial.probe=lambda:None
panels.toolbox_serial._launch=forbidden
panels.toolbox_wifi.available=lambda *_:False
panels.toolbox_wifi.read_once=forbidden
for module in ("toolbox_photo","toolbox_scan","toolbox_checksum","toolbox_qr","toolbox_timer"):
    importlib.import_module(module).available=lambda *_:None
toolbox_timer.Channel.open=forbidden
toolbox_calculator.CalculatorChannel.request=forbidden
reveal._xterm=lambda:None
reveal._open_terminal=reveal.applications=reveal.open_with=forbidden
ui.query=forbidden

# Do not route through host.query. Only the isolated SQLite owner, no socket or worker.
root=Path(os.environ["TMPDIR"])
project=root/"Sample"
project.mkdir(mode=0o700)
doc=project/"notes.txt"
doc.write_text("Offline sample",encoding="utf-8")
store=ui.Store(root/"state",init=True)
with store.tx() as db:
    # Required by Store.access in this empty, disposable database only.
    store.update(db,executor=True,baseUrl="https://model.invalid",model="offline")
    grant=store.grant(db,wb.LOCAL,ui.uid(),"Sample",project,True,False,workbench=True)
def attach():
    return desktop_ops.request(store,dict(mode="attach",projectID=grant,path="notes.txt"))
refs=[attach()]

# The socket has no server. It only pins this disposable identity for GTK.
identity=store.root/"identity"
identity.write_bytes(bytes(32))
identity.chmod(0o600)
sock=socket.socket(socket.AF_UNIX)
sock.bind(str(store.root/host.LOCAL))
peer="a"*64
rid=uid()
remote=root/"Linked"
remote.mkdir(mode=0o700)
other=root/"Other"
other.mkdir(mode=0o700)
rpc=tasks.Tasks(store)
def authorize(db):
    return store.grant(db,peer,rid,"Linked",remote,True,False)

def seed():
    with store.tx() as db:
        db.execute("INSERT INTO peers(id,address,epoch) VALUES(?,?,?)",(peer,b"{}",uid()))
        g=authorize(db)
        store.grant(db,peer,uid(),"Other",other,False,False)
    base=dict(version=2,projectID=rid,grantID=g)
    rpc.handle(peer,dict(base,operation="followStart",operationID=uid(),kind="brief",folder=".",once=True))
    # Both visible names and prompts match. Identity has to select the row.
    ops=[dict(base,operation="create",operationID=uid(),text="Inspect the same document") for i in range(14)]
    records=[rpc.handle(peer,op)["receipt"] for op in ops]
    with store.tx() as db:
        for index,r in enumerate(records):
            t=tasks.load(db,r["conversationID"],peer)
            if index==1:
                t.update(phase="waiting",expires=now()+(240 if language=="zh" else -5),
                         card=dict(pendingApproval=dict(runID=t["run"],conversationID=t["id"],
                         workspaceID=rid,canAllow=True,changesState=True,callID=uid(),
                         toolName="files.edit",text="UNPUBLISHED_DETAIL")))
                tasks.save(db,t)
            elif index==0:
                t.update(output="UNCONFIRMED_OUTPUT",reason="timeout")
                tasks.finish(db,t,"failed")
            else:
                t["output"]="Other result"
                tasks.finish(db,t,"completed")
    assert len(set(x["conversationID"][-8:] for x in records))==14
    return base,ops,records

def snapshot():
    with store.tx() as db:
        return tuple(tuple(tuple(row) for row in db.execute("SELECT * FROM "+table+" ORDER BY rowid"))
                     for table in ("tasks","receipts","grants","follow_plans"))

def labels(node,mapped=True):
    return [x.get_text() for x in children(node)
            if isinstance(x,Gtk.Label) and (not mapped or x.get_mapped())]
def matches(d,r):
    return [b for b in children(d) if isinstance(b,Gtk.Button) and b.get_mapped()
            and "Linked" in labels(b) and b.get_tooltip_text()==ui.tr("View device task","查看设备任务")
            and any(r["conversationID"][-8:] in s
                and r["runID"][-8:] in s for s in labels(b.get_parent()))]
def row(d,r):
    result=matches(d,r)
    assert len(result)==1
    return result[0]
def dialog(w,title):
    found=[x for x in Gtk.Window.list_toplevels() if x.get_mapped() and x.get_transient_for()==w.win
           and x.get_title()==title and x.get_modal()]
    assert len(found)<=1
    return found[0] if found else None

# Observe the real detail reader. No extra reads, intercepted decisions or forced refreshes.
stats=None
original_detail=schedule_runs.device_detail
def counted_detail(*args,**kwargs):
    trace=stats if kwargs.get("refresh") else None
    if trace is not None:
        trace[0]+=1
    try:
        return original_detail(*args,**kwargs)
    except BaseException as exc:
        if trace is not None:
            trace[1]+=1
            trace[2]+=int(isinstance(exc,Reject))
        raise
schedule_runs.device_detail=counted_detail

def timeout_state(d,start,step,tags):
    def mask(nodes):
        return sum(1<<i for i,tag in enumerate(tags) if any(tag in x.get_text() for x in nodes))
    panel=d.get_child()
    labels_all=[x for x in children(d) if isinstance(x,Gtk.Label)]
    inside=[x for x in children(panel) if isinstance(x,Gtk.Label)] if panel else []
    def under(widget,role):
        while widget is not None:
            if widget.get_css_name()==role:
                return True
            widget=widget.get_parent()
        return False
    popup=mask([x for x in labels_all if under(x,"tooltip") or under(x,"popover")])
    stack=int(isinstance(panel,Gtk.Stack) and panel.get_visible_child_name()=="detail")
    slot=("late_page","detail_revoke","regrant","visible_list_regrant","late_regrant").index(step)
    calls,errors,denied=stats or (0,0,0)
    print("DIAG pane=%d stale=%d visible=%d inside=%d popup=%d mapped=%d detail=%d calls=%d errors=%d denied=%d ms=%d" %
          (slot,mask(labels_all),mask([x for x in labels_all if x.get_mapped()]),mask(inside),popup,
           int(d.get_mapped()),stack,calls,errors,denied,round(1000*(time.monotonic()-start))),flush=True)

def clear_time(d,start,step,forbidden_texts):
    # Observation latency includes GLib scheduling and the first settled GTK frame.
    for _ in range(210):
        if all(not any(tag in line for tag in forbidden_texts) for line in labels(d,False)):
            assert d.get_mapped()
            count=d.get_frame_clock().get_frame_counter()
            d.queue_draw()
            yield from wait(lambda:d.get_frame_clock().get_frame_counter()>count)
            assert all(not any(tag in line for tag in forbidden_texts) for line in labels(d,False))
            print("FRAME",step,"clear_ms",round((time.monotonic()-start)*1000),flush=True)
            return
        yield 15
    timeout_state(d,start,step,forbidden_texts)
    raise TimeoutError(step)

def offline_call(self,**args):
    assert self.root==store.root
    if args==dict(action="desktop"):
        with store.tx() as db:
            return wb.state(store,db,desktop=True)
    if args==dict(action="provider",mode="read"):
        return dict(model="offline")
    if args==dict(action="compose",mode="files",projectID=grant,folder=""):
        return desktop_ops.request(store,args)
    forbidden()
ui.Window.call=offline_call

# Gate permits no executable, even xdotool. Use only XTEST on this private Xvfb.
x11=c.CDLL("libX11.so.6")
xt=c.CDLL("libXtst.so.6")
def api(lib,name,result,*args):
    call=getattr(lib,name)
    call.argtypes,call.restype=args,result
    return call
ptr,ulong,integer=c.c_void_p,c.c_ulong,c.c_int
display=api(x11,"XOpenDisplay",ptr,c.c_char_p)(None)
assert display
root_window=api(x11,"XDefaultRootWindow",ulong,ptr)(display)
translate=api(x11,"XTranslateCoordinates",integer,ptr,ulong,ulong,integer,integer,
              c.POINTER(integer),c.POINTER(integer),c.POINTER(ulong))
motion=api(xt,"XTestFakeMotionEvent",integer,ptr,integer,integer,integer,ulong)
button=api(xt,"XTestFakeButtonEvent",integer,ptr,c.c_uint,integer,ulong)
key=api(xt,"XTestFakeKeyEvent",integer,ptr,c.c_uint,integer,ulong)
focus=api(x11,"XSetInputFocus",integer,ptr,ulong,integer,ulong)
sync=api(x11,"XSync",integer,ptr,integer)
escape_code=api(x11,"XKeysymToKeycode",c.c_ubyte,ptr,ulong)(display,0xff1b)
assert escape_code
def press(b):
    assert b and b.get_mapped() and b.is_sensitive() and b.get_width()>0
    win=b.get_root()
    x,y=b.translate_coordinates(win,b.get_width()/2,b.get_height()/2)
    hit=win.pick(x,y,Gtk.PickFlags.DEFAULT)
    assert hit and (hit==b or hit.is_ancestor(b))
    rx,ry,child=integer(),integer(),ulong()
    assert translate(display,win.get_surface().get_xid(),root_window,int(x),int(y),
                     c.byref(rx),c.byref(ry),c.byref(child))
    assert motion(display,-1,rx.value,ry.value,0)
    assert button(display,1,1,0) and button(display,1,0,0)
    sync(display,0)
def escape(win):
    focus(display,win.get_surface().get_xid(),2,0)
    assert key(display,escape_code,1,0) and key(display,escape_code,0,0)
    sync(display,0)

def children(widget):
    yield widget
    kid=widget.get_first_child()
    while kid:
        yield from children(kid)
        kid=kid.get_next_sibling()
def find(widget,title):
    matches=[x for x in children(widget) if isinstance(x,Gtk.Button) and x.get_mapped()
             and x.get_tooltip_text()==title]
    return matches[0] if len(matches)==1 else None
def mark(buf):
    return tuple(buf.get_iter_at_mark(k).get_offset() for k in (buf.get_insert(),buf.get_selection_bound()))
def wait(test):
    for _ in range(160):
        if test():
            return
        yield 75
    raise TimeoutError()
def svg():
    for name in ("settings","temporary","inspector"):
        path=app/"Desktop"/(name+"-symbolic.svg")
        pix=GdkPixbuf.Pixbuf.new_from_file_at_scale(str(path),24,24,True)
        assert pix.get_width()>0 and pix.get_height()>0 and pix.get_has_alpha()
        assert any(pix.get_pixels()[3::4])
    print("SVG decode=3 nonempty=3",flush=True)

def work():
    global stats
    global saved_before_close
    yield from wait(lambda:hasattr(ui,"ui") and ui.ui.state and not ui.ui.loading)
    w=ui.ui

    svg()
    w.win.set_default_size(1320 if ui.zh else 740,800)
    yield 450
    width=w.win.get_width()
    assert (width>1024 if ui.zh else width<800)
    assert w.state["tasks"]==[] and len(w.state["projects"])==1

    w.select(grant)
    yield from wait(lambda:not w.loading and w.edit and w.project==grant and w.task is None)
    initial=wb.draft(store,grant,None)
    saved=wb.draft(store,grant,None,dict(initial,content="Keep draft",operationID=ui.uid(),
                                         cursor=1,anchor=5,files=refs))
    w.load_draft()
    w.render()
    yield 500
    def intact():
        assert w.project==grant and w.task is None and not w.busy
        assert w.files==refs and w.contents()=="Keep draft" and mark(w.buf)==(1,5)
        assert wb.draft(store,grant,None)==saved and [attach()]==refs
    intact()
    print("START",language,width,w.win.get_height(),"gtk",Gtk.get_major_version(),Gtk.get_minor_version(),flush=True)

    tr=ui.tr
    title=tr("Tasks from Devices","来自设备的任务")
    back=tr("Back","返回")
    next_label=tr("Next","下一页")
    sel=w.selection
    press(w.center_button)
    yield from wait(lambda:w.center and not w.loading and sel.scope is not None)
    yield 300
    assert not sel.devices.get_visible()
    base,ops,records=seed()
    expected=snapshot()
    assert list(map(len,expected))==[14,15,3,1]
    w.show_center(grant)
    yield from wait(lambda:not w.loading and sel.scope[0]==grant)
    assert not sel.devices.get_visible()
    w.show_center()
    yield from wait(lambda:not w.loading and sel.devices.get_mapped())
    w.filter_center(True)
    assert w.archived and not sel.devices.get_visible()
    w.filter_center(False)
    sel.toggle() # no selectable local rows in this private center
    assert sel.editing and not sel.devices.get_visible()
    sel.toggle()
    assert not sel.editing
    yield from wait(lambda:sel.devices.get_mapped() and sel.followups.get_mapped())
    yield 300
    press(sel.followups)
    follow_title=tr("Project Follow-ups","项目跟进")
    yield from wait(lambda:dialog(w,follow_title))
    plan=dialog(w,follow_title)
    yield from wait(lambda:find(plan,tr("View follow-up","查看跟进详情")))
    assert "Linked" in labels(find(plan,tr("View follow-up","查看跟进详情")))
    assert tr("Project brief","项目简报") in " ".join(labels(plan))
    assert not any(r["conversationID"][-8:] in " ".join(labels(plan)) for r in records)
    escape(plan)
    yield from wait(lambda:not plan.get_mapped())
    assert snapshot()==expected

    held=[]
    hold=[]
    forward=w.async_call
    def intercept(work,done):
        if hold and Path(work.__code__.co_filename).name=="schedule_panel.py":
            tag=hold.pop()
            forward(work,lambda value:held.append((tag,done,value)))
        else:
            forward(work,done)
    w.async_call=intercept
    def release(tag):
        assert len(held)==1
        key,done,value=held.pop()
        assert key==tag and value and value[0]
        done(value)
    def enter():
        yield from wait(lambda:sel.devices.get_mapped() and sel.devices.get_width()>0)
        yield 180
        press(sel.devices)
        yield from wait(lambda:dialog(w,title))
        return dialog(w,title)
    def focus_row(d,r):
        return len(matches(d,r))==1 and d.get_focus()==row(d,r)
    def open_row(d,r):
        yield from wait(lambda:matches(d,r))
        yield 240
        b=row(d,r)
        press(b)
        yield from wait(lambda:find(d,back))
        view=labels(d)
        assert any(r["conversationID"][-8:] in s and r["runID"][-8:] in s for s in view)
        assert "Inspect the same document" in view
        assert "UNPUBLISHED_DETAIL" not in " ".join(view)
        assert [x for x in children(d.get_child()) if isinstance(x,Gtk.Button) and x.get_mapped()]==[find(d,back)]
        return b
    def detached(d,b):
        assert b.get_root() is None and not b.get_mapped() and d.get_focus()!=b
        assert b.get_tooltip_text()==tr("View device task","查看设备任务")
        assert all(x!=b and "Linked" not in (x.get_tooltip_text() or "") for x in children(d))
        assert "Linked" not in " ".join(labels(d,False))
    hold.append("filter")
    d=yield from enter()
    yield from wait(lambda:held)
    # Force a source-side change while a real worker reply waits in the driver.
    start=time.monotonic()
    sel.status.set_selected(1)
    yield from wait(lambda:not d.get_mapped())
    print("FRAME filter_close clear_ms",round((time.monotonic()-start)*1000),flush=True)
    sel.status.grab_focus()
    yield 100
    prior=w.win.get_focus()
    assert prior and (prior==sel.status or prior.is_ancestor(sel.status))
    release("filter")
    yield 200
    assert not d.get_mapped() and "Linked" not in labels(d,False) and w.win.get_focus()==prior
    sel.status.set_selected(0)
    d=yield from enter()
    yield from wait(lambda:find(d,next_label) and matches(d,records[-1]))
    assert sum(bool(matches(d,x)) for x in records)==12
    assert tr("Project brief","项目简报") not in " ".join(labels(d))
    hold.append("page")
    yield from wait(lambda:held)
    move=find(d,next_label)
    pos=move.get_ancestor(Gtk.ScrolledWindow).get_vadjustment()
    assert pos.get_upper()>pos.get_page_size()
    pos.set_value(pos.get_upper()-pos.get_page_size())
    yield 350
    press(move)
    target=records[1]
    failed=records[0]
    yield from wait(lambda:matches(d,failed) and matches(d,target))
    yield 240
    assert sum(bool(matches(d,x)) for x in records)==2
    row(d,failed).grab_focus()
    yield 150
    assert focus_row(d,failed)
    start=time.monotonic()
    release("page")
    yield from clear_time(d,start,"late_page",[records[-1]["conversationID"][-8:]])
    assert focus_row(d,failed) and matches(d,target) and not matches(d,records[-1])
    yield from open_row(d,failed)
    assert tr("The operation timed out.","操作超时。") in labels(d)
    assert "UNCONFIRMED_OUTPUT" not in " ".join(labels(d,False))
    escape(d)
    yield from wait(lambda:focus_row(d,failed))
    yield from open_row(d,target)
    note=tr("The request expired. Wait for the final status.","请求已过期，请等待最终状态。")
    assert (note in labels(d))==(language=="en")
    if language=="zh":
        assert "请在发起设备联网后打开原任务，核对仍待审批的请求。" in labels(d)
    assert snapshot()==expected
    print("TRACE scope=1 archived=1 multi_controlled=1 follow=1 late_filter=1 late_page=1 failed=1 waiting=1",flush=True)

    # Controlled completion after the second page was opened. No approval is sent.
    # Exercise a continuous run, exact multibyte boundary and withheld tail.
    head="First line\n"
    preview=head+"x"*(4095-len(head))+"尾"
    suffix="UNSHOWN_SUFFIX"
    output=preview+"y"*(262144-len((preview+suffix).encode()))+suffix
    assert len(output.encode())==262144 and output[:4096]==preview
    ticks=[time.monotonic()]
    def beat():
        ticks.append(time.monotonic())
        return True
    timer=GLib.timeout_add(40,beat)
    with store.tx() as db:
        t=tasks.load(db,target["conversationID"],peer)
        t.update(output=output)
        tasks.finish(db,t,"completed")
    expected=snapshot()
    def completed():
        view=labels(d)
        return (tr("Result preview","结果预览") in view and output[:4096] in view and
                "UNSHOWN_SUFFIX" not in " ".join(view) and note not in view)
    yield from wait(completed)
    result,=[x for x in children(d) if isinstance(x,Gtk.Label) and x.get_mapped()
             and x.get_text()==preview]
    scroller=result.get_ancestor(Gtk.ScrolledWindow)
    adjust=scroller.get_vadjustment()
    frame=d.get_frame_clock().get_frame_counter()
    d.queue_draw()
    yield from wait(lambda:d.get_frame_clock().get_frame_counter()>frame and
                    adjust.get_upper()>adjust.get_page_size()>0)
    assert result.get_layout().get_line_count()>1 and not result.get_layout().is_ellipsized()
    assert adjust.get_upper()>=result.get_height()>adjust.get_page_size()
    assert scroller.get_hadjustment().get_upper()<=scroller.get_hadjustment().get_page_size()+1
    adjust.set_value(0)
    yield 120
    assert adjust.get_value()<1
    adjust.set_value(adjust.get_upper()-adjust.get_page_size())
    yield 180
    assert adjust.get_value()>0 and abs(adjust.get_upper()-adjust.get_value()-adjust.get_page_size())<1
    assert completed() and len(ticks)>2 and GLib.source_remove(timer)
    ticks.append(time.monotonic())
    print("FRAME preview bytes=262144 chars=4096 withheld=1 scrolled=1 max_gap_ms",
          round(1000*max(b-a for a,b in zip(ticks,ticks[1:]))),flush=True)
    assert "请在发起设备联网后打开原任务，核对仍待审批的请求。" not in labels(d)
    yield 180
    press(find(d,back))
    yield from wait(lambda:focus_row(d,target))
    assert find(d,next_label) and not matches(d,failed)
    escape(d)
    yield from wait(lambda:not d.get_mapped())
    # Reopen against the same private DB. No loopback service and no retransmission.
    recovered=tasks.Tasks(ui.Store(store.root)).handle(peer,dict(base,operation="receipt",
                                                operationID=ops[1]["operationID"]))
    assert recovered["receipt"]==target
    d=yield from enter()
    detail_button=yield from open_row(d,target)
    assert completed() and snapshot()==expected
    print("TRACE return_identity=1 moved=2_to_1 reopened=1 preview=4096 withheld=1",flush=True)

    with store.tx() as db:
        store.revoke(db,peer,rid)
        assert not db.execute("SELECT 1 FROM grants WHERE peer=? AND project=?",(peer,rid)).fetchone()
    stats=[0,0,0]
    start=time.monotonic()
    stale=["Linked","First line","Inspect the same document",target["conversationID"][-8:]]
    yield from clear_time(d,start,"detail_revoke",stale)
    detached(d,detail_button)
    with store.tx() as db:
        fresh=authorize(db)
    assert fresh!=base["grantID"]
    start=time.monotonic()
    yield from clear_time(d,start,"regrant",stale)
    detached(d,detail_button)
    yield 1400
    assert not matches(d,target) and not find(d,back) and "Linked" not in labels(d,False)
    assert snapshot()[:2]==expected[:2]
    new=rpc.handle(peer,dict(ops[1],grantID=fresh,operationID=uid()))["receipt"]
    yield from wait(lambda:matches(d,new))
    assert sum(bool(matches(d,x)) for x in records)==0
    old_button=row(d,new)
    expected=snapshot()
    hold.append("regrant")
    yield from wait(lambda:held)
    with store.tx() as db:
        store.revoke(db,peer,rid)
        newest=authorize(db)
    assert newest not in (base["grantID"],fresh)
    start=time.monotonic()
    yield from clear_time(d,start,"visible_list_regrant",["Linked",new["conversationID"][-8:]])
    detached(d,old_button)
    before=time.monotonic()
    release("regrant")
    old_button.emit("clicked")
    yield from clear_time(d,before,"late_regrant",["Linked",new["conversationID"][-8:]])
    detached(d,old_button)
    yield 1350
    assert d.get_mapped() and "Linked" not in labels(d,False) and not find(d,back)
    detached(d,old_button)
    detached(d,detail_button)
    print("TRACE project_tooltips=0 detached=2 revoked=1 regranted=1",flush=True)
    assert snapshot()[:2]==expected[:2] and not snapshot()[3]
    escape(d)
    yield from wait(lambda:not d.get_mapped())
    assert not held and not hold
    w.async_call=forward
    print("ACTION schedules=0 controls=0 late_button_signal=1 stale_visible=0",flush=True)
    w.select(grant)
    yield from wait(lambda:w.page=="task" and not w.loading)
    yield 500
    assert w.flush()
    intact()
    saved_before_close=saved
    w.win.close()
    assert w.closed


def fail(kind,error,tb):
    unexpected.append(True)
    print("FIRST",kind.__name__,[(Path(x.filename).name,x.lineno) for x in traceback.extract_tb(tb)],flush=True)
    if hasattr(ui,"ui"):
        ui.ui.win.get_application().quit()

def tick():
    global passed
    try:
        GLib.timeout_add(next(steps),tick)
    except StopIteration:
        passed=True
    except BaseException:
        fail(*sys.exc_info())
    return False

sys.excepthook=fail
sys.argv=["desktop","--language",language,"--state-root",str(store.root)]
steps,passed=work(),False
GLib.timeout_add(150,tick)
try:
    assert ui.main()==0
    assert passed and ui.ui.closed and not unexpected
    assert wb.draft(store,grant,None)==saved_before_close
    print("RETURN grant=1 task=0 attachments=1 cursor=1 anchor=5 original=1",flush=True)
finally:
    sock.close()
    api(x11,"XCloseDisplay",integer,ptr)(display)
