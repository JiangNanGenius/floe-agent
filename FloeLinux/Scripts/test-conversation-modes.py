#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Offline SQLite + workbench + actual Worker loop. Only the JSONL model child is synthetic."""

from pathlib import Path
import os
import socket
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Device"))
import agent
import continuation
from types import SimpleNamespace
import conversation_mode as modes
import desktop_ops
import host
import models
import tasks
import workbench
from store import Reject, Store, encode, uid


ENGINE = r'''
import json
start = json.loads(input())
rid = start["id"]
assert start["op"] == "start" and start["model"] == "synthetic"
names = [s["name"] for s in start["tools"]]
mode = start["mode"]
prompt = start["messages"][-1]["content"]
def event(kind, **data):
    print(json.dumps(dict(v=1, id=rid, event=kind, **data)), flush=True)

def call(i, name, **args):
    event("tool", name=name, callId=str(i), arguments=args)
    while True:
        reply = json.loads(input())
        if reply["op"] != "steer":
            break
    assert reply["callId"] == str(i) and reply["op"] == "result"
    return reply

if mode in ("chat", "plan"):
    if prompt == "schema drift":
        assert "files.create" in names and "files.edit" in names
    else:
        assert not {"files.create","files.edit","exec.shell"}.intersection(names)
    assert ("plan.submit" in names) == (mode == "plan")
    assert "user.question" in names or "Read-only continuation" in prompt
    if prompt == "denied":
        assert "files.read" not in names
        assert call(1, "files.read",path="read.txt")["error"]
    if prompt in ("audit", "schema drift"):
        assert call(1, "files.read", path="read.txt")["text"] == "local text"
        assert call(2, "files.create", path="forbidden.txt",content="no")["error"]
        assert call(3, "files.edit", path="read.txt",content="no")["error"]
        assert call(4, "exec.shell",command="false")["error"]
        assert call(5, "fake.write", path="read.txt")["error"]
        assert call(6, "files.read", path="other/private.txt")["error"]
        assert call(7, "files.read", path="../read.txt")["error"]
        assert call(8, "files.read", path="alias.txt")["error"]
        assert call(9, "files.read", path="read.txt",extra="x")["error"]
        assert call(10, "files.list")["error"] == (mode == "chat")
        assert call(11, "plan.submit",plan="  ")["error"]
        if mode == "chat":
            assert call(12,"plan.submit",plan="unauthorized")["error"]
    if prompt == "ask":
        assert call(13,"user.question",question="Choose")["text"] == "answer"
    if prompt == "follow":
        assert any("Step 1" in m["content"] and m["role"]=="assistant" for m in start["messages"])
    if mode == "plan" and prompt != "no submission":
        assert not call(15,"plan.submit",plan="Step 1\nStep 2")["error"]
        assert call(16,"plan.submit",plan="overwrite")["error"]
else:
    assert mode == "agent" and "files.create" in names and "plan.submit" not in names
    if prompt == "read device report":
        reply = call(18, "files.read", path="report.txt")
        assert not reply["error"]
        event("delta", text=reply["text"].splitlines()[0])
        event("done")
        raise SystemExit
    if prompt == "review":
        assert call(17,"files.create",path="review.txt",content="x")["error"]
event("delta", text=mode+" reply")
event("done")
'''


class Modes(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.root = self.base / "project"
        self.root.mkdir()
        (self.root / "read.txt").write_text("local text")
        (self.root / "alias.txt").symlink_to("read.txt")
        other = self.root / "other"
        other.mkdir()
        (other / "private.txt").write_text("not shared")
        self.engine = self.base / "synthetic"
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)
        self.engine.chmod(0o700)
        self.store = Store(self.base/"state", init=True)
        self.project = uid()
        with self.store.tx() as db:
            Store.update(db, model="synthetic", executor=True, baseUrl="http://127.0.0.1")
            self.grant = self.store.grant(db,"workbench",self.project,"Lab",self.root,True,False,workbench=True)
            self.store.grant(db,"workbench",uid(),"Other",other,True,False,workbench=True)
        # macOS developer tools may refuse SIGKILL on the system Python process
        # group. This single-process test peer exits on done or stdin EOF.
        if sys.platform == "darwin":
            def reap(proc):
                proc.stdin.close()
                proc.wait(timeout=3)
                proc.stdout.close()
            cleanup = patch.object(agent, "terminate", reap)
            cleanup.start()
            self.addCleanup(cleanup.stop)
        self.stop = threading.Event()
        self.worker = agent.Worker(self.store,self.engine,self.stop)
        self.addCleanup(self.stop.set)

    def call(self, mode, **data):
        req = dict(projectID=self.grant, mode=mode, **data)
        return desktop_ops.request(self.store,req)

    def start(self, value="agent", prompt="test", **extra):
        return self.call("start", taskMode=value, text=prompt, operationID=uid(), files=[], **extra)

    def read(self, t):
        return self.call("read",task=t["id"])

    def native(self, **req):
        server = object.__new__(host.Host)
        server.store = self.store
        server.temporary_epoch = uid()
        left, right = socket.socketpair()
        with left, right:
            left.settimeout(3)
            left.sendall(encode(req))
            left.shutdown(socket.SHUT_WR)
            server.local_request(right,threading.Semaphore())
            return host.read_local(left)

    def run_one(self, t, value):
        self.assertTrue(self.worker.next_task())
        result = self.read(t)
        self.assertEqual((result["status"],result["taskMode"],result["answer"]),
                         ("completed",value,value+" reply"))
        return result

    def test_desktop_and_web(self):
        self.assertEqual(self.native(action="desktop")["taskModes"],list(modes.MODES))
        a = self.start("chat")
        b = self.start("plan")
        self.native(action="web-scope", mode="set", projectID=self.grant, revision="", shared=True, files=False)
        shared = workbench.api(self.store, "GET", "/api/state", {})["projects"][0]["id"]
        body = dict(operationID=uid(),projectID=shared,text="normal")
        api = lambda method,path,body=None: workbench.api(self.store,method,path,body or {})
        with self.assertRaises(Reject):
            api("POST","/api/tasks",dict(body,taskMode="chat"))
        c = api("POST","/api/tasks",body)
        self.assertEqual([x["id"] for x in api("GET","/api/state")["tasks"]],[c["id"]])
        for item in (a,b):
            path = "/api/tasks/"+item["id"]
            with self.assertRaises(Reject):
                api("GET",path)
            with self.assertRaises(Reject):
                api("POST",path+"/stop",dict(operationID=uid(),native=True))
            reply = self.native(action="ui",method="POST",path=path+"/stop",body=dict(operationID=uid()))
            self.assertNotIn("failure",reply)
            self.assertFalse(self.read(item)["canStop"])
        self.assertEqual(api("GET","/api/tasks/"+c["id"])["id"],c["id"])
        self.assertFalse(api("POST","/api/tasks/"+c["id"]+"/stop",dict(operationID=uid()))["canStop"])

    def test_old_agent(self):
        t = self.call("start",files=[],operationID=uid(),text="legacy")
        with self.store.tx() as db:
            old = workbench.get_task(self.store,db,t["id"])
            old.pop("taskMode",None)
            tasks.save(db,old)
        self.run_one(t,"agent")

    def test_chat_and_plan_ceiling(self):
        for value in ("chat","plan"):
            t = self.start(value,"audit")
            with patch.object(agent,"shell",side_effect=AssertionError), \
                 patch.object(agent,"create_file",side_effect=AssertionError), \
                 patch.object(agent,"prepare_edit",side_effect=AssertionError):
                result = self.run_one(t,value)
            self.assertEqual(result["plan"],"Step 1\nStep 2" if value=="plan" else "")
            self.assertEqual((self.root/"read.txt").read_text(),"local text")
            self.assertFalse((self.root/"forbidden.txt").exists())
            self.assertFalse(self.worker.next_task())
            self.store = Store(self.store.root)
            self.assertEqual(self.read(t)["plan"],result["plan"])

    def test_no_fake_plan(self):
        t = self.start("plan","no submission")
        self.assertTrue(self.worker.next_task())
        self.assertEqual((self.read(t)["status"],self.read(t)["plan"]),("failed",""))

    def test_draft_and_replay(self):
        initial = workbench.draft(self.store,self.grant,None)
        first = workbench.draft(self.store,self.grant,None,dict(initial,content="Q",taskMode="chat"))
        self.assertEqual(workbench.draft(Store(self.store.root),self.grant,None)["taskMode"],"chat")
        req = dict(files=[],text="Q",operationID=first["operationID"],draftRevision=first["revision"])
        with self.assertRaises(Reject):
            self.call("start",taskMode="agent",**req)
        t = self.call("start",taskMode="chat",**req)
        self.assertEqual(self.call("start",taskMode="chat",**req)["id"],t["id"])
        self.assertEqual(workbench.draft(self.store,self.grant,t["id"])["taskMode"],"chat")
        for value in ("agent","plan",None,"",{},False):
            with self.assertRaises(Reject):
                self.call("start",taskMode=value,**req)
        with self.assertRaises(Reject):
            workbench.api(self.store,"POST","/api/tasks",{k:req[k] for k in ("operationID","text")} | {"projectID":self.grant})
        with self.store.tx() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM tasks").fetchone()[0],1)

    def test_queued_follow_and_mode_swap(self):
        t = self.start("plan")
        req = dict(operationID=uid(),task=t["id"],run=t["run"],text="follow")
        with self.assertRaises(Reject):
            self.call("enqueue",taskMode="agent",**req)
        self.call("enqueue",**req)
        self.call("enqueue",taskMode="plan",**req)
        with self.assertRaises(Reject):
            workbench.guide(self.store,dict(req,projectID=self.grant,taskMode="chat"))
        workbench.guide(self.store,dict(req,projectID=self.grant,operationID=uid()))
        first = self.run_one(t,"plan")
        second = self.run_one(dict(id=first["nextTask"]),"plan")
        self.assertFalse(second["nextTask"])
        follow = dict(operationID=uid(),text="follow",task=second["id"],run=second["run"])
        third = self.call("follow",**follow)
        self.assertEqual(self.call("follow",**follow)["id"],third["id"])
        for changes in (dict(taskMode="chat"),dict(task=t["id"],run=t["run"])):
            with self.assertRaises(Reject):
                self.call("follow",**(follow | changes))
        self.run_one(third,"plan")
        self.assertFalse(self.worker.next_task())


    def test_real_question_and_agent_review(self):
        for mode in ("agent","chat","plan"):
            t = self.start(mode,"review" if mode=="agent" else "ask")
            worker = threading.Thread(target=self.worker.next_task, daemon=True)
            worker.start()
            try:
                until = time.monotonic()+5
                while time.monotonic() < until:
                    card = self.native(action="pending",task=t["id"])
                    if card:
                        break
                    time.sleep(0.03)
                self.assertTrue(card)
                args = dict(task=t["id"],run=t["run"],id=uid())
                if mode=="agent":
                    args.update(call=card["card"]["pendingApproval"]["callID"],decision="deny")
                    workbench.resolve(self.store,args,None)
                else:
                    args.update(request=card["card"]["pendingQuestion"]["requestID"])
                    with self.assertRaises(Reject):
                        workbench.resolve(self.store,dict(args,taskMode="agent"),"answer")
                    workbench.resolve(self.store,args,"answer")
                worker.join(5)
                self.assertFalse(worker.is_alive())
                self.assertEqual(self.read(t)["status"],"completed")
                self.assertFalse((self.root/"review.txt").exists())
            finally:
                if worker.is_alive():
                    self.stop.set()
                    worker.join(3)

    def test_regrant_blocks_original_and_skips_dispatch(self):
        t = self.start("chat")
        with self.store.tx() as db:
            self.store.grant(db,"workbench",self.project,"Lab",self.root,True,False,workbench=True)
        with self.assertRaises(Reject):
            self.read(t)
        with patch.object(agent.Worker,"run",side_effect=AssertionError):
            self.assertTrue(self.worker.next_task())
        with self.store.tx() as db:
            self.assertEqual(tasks.load(db,t["id"],"workbench",local=True)["phase"],"blocked")

    def test_no_files_and_nested_attachment(self):
        with self.assertRaises(Reject):
            self.call("attach",path="other/private.txt")
        # Even a caller that already has the exact file metadata must fail at start.
        with self.store.tx() as db:
            grant = desktop_ops.binding(self.store, db, self.grant)
            hidden, _ = desktop_ops.read_attachment(grant, "other/private.txt")
        with self.assertRaises(Reject):
            self.call("start",taskMode="chat",files=[hidden],text="inspect",operationID=uid())
        with self.store.tx() as db:
            self.grant=self.store.grant(db,"workbench",self.project,"Lab",self.root,False,False,workbench=True)
        for value in ("chat","plan"):
            self.run_one(self.start(value,"denied"),value)

    def test_remote_does_not_gain_native_modes(self):
        local = self.start("plan")
        peer = "a"*64
        with self.store.tx() as db:
            db.execute("INSERT INTO peers(id,address) VALUES(?,?)",(peer,b"{}"))
            grant = self.store.grant(db,peer,self.project,"Other",self.root,True,False)
        rpc = tasks.Tasks(self.store)
        req = dict(version=2,projectID=self.project,grantID=grant)
        create = dict(req,operation="create",operationID=uid(),text="standard")
        with self.assertRaises(Reject):
            rpc.handle(peer,dict(create,taskMode="plan"))
        with self.assertRaises(Reject):
            rpc.handle(peer,dict(req,operation="progress",conversationID=local["id"]))
        reply = rpc.handle(peer,create)
        with self.store.tx() as db:
            t = tasks.load(db,reply["receipt"]["conversationID"],peer)
            self.assertNotIn("taskMode",t)
            with self.assertRaises(Reject):
                modes.mode(dict(t,taskMode="chat"))
        self.assertEqual(reply["receipt"]["state"],"accepted")

    def interrupt(self, mode):
        item = self.start(mode)
        with self.store.tx() as db:
            task = workbench.get_task(self.store,db,item["id"])
            task["phase"]="running"
            if mode=="plan":
                task["plan"]="Draft step"
            tasks.save(db,task)
        self.store = Store(self.store.root)
        self.worker = agent.Worker(self.store,self.engine,self.stop)
        self.worker.recover()
        restored=self.read(item)
        self.assertEqual((restored["status"],restored["taskMode"]),("interrupted",mode))
        self.assertFalse(self.worker.next_task())
        return item

    def resume(self, item, args, instruction=None):
        with self.store.tx() as db:
            task = workbench.get_task(self.store,db,item["id"])
            grant = continuation.access_task(self.store,db,task)
            return continuation.resume(self.store,db,task,grant,args,instruction)

    def test_restart_review_resume_and_idempotence(self):
        for value in ("chat","plan"):
            t = self.interrupt(value)
            args=SimpleNamespace(confirm=None,id=None)
            review=self.resume(t,args)
            self.assertEqual(review["review"]["taskMode"],value)
            if value=="plan":
                self.assertEqual(review["review"]["plan"],"Draft step")
            args.confirm=review["reviewDigest"]
            args.id=uid()
            result=self.resume(t,args,"continue")
            self.assertEqual(self.resume(t,args,"continue"),result)
            with self.assertRaises(Reject):
                self.resume(t,args,"changed")
            self.assertTrue(self.worker.next_task())
            self.assertFalse(self.worker.next_task())
            with self.store.tx() as db:
                resumed=tasks.load(db,result["receipt"]["conversationID"],"local",local=True)
                self.assertEqual((resumed["phase"],resumed["taskMode"]),("completed",value))
                if value=="plan":
                    self.assertIn("Step 1",resumed["output"])

    def test_revoke_after_resume_confirmation(self):
        t = self.interrupt("plan")
        args = SimpleNamespace(confirm=None,id=None)
        args.confirm=self.resume(t,args)["reviewDigest"]
        args.id=uid()
        child=self.resume(t,args,"continue")["receipt"]["conversationID"]
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?",(self.grant,))
        with self.assertRaises(Reject):
            self.resume(t,args,"continue")
        with patch.object(agent.Worker,"run",side_effect=AssertionError):
            self.assertTrue(self.worker.next_task())
        with self.store.tx() as db:
            self.assertEqual(tasks.load(db,child,"local",local=True)["phase"],"blocked")


    def test_changed_model_not_reused(self):
        t = self.start("plan")
        with self.store.tx() as db:
            Store.update(db,model="different")
        with patch.object(agent.Worker,"run",side_effect=AssertionError):
            self.assertTrue(self.worker.next_task())
        result = self.read(t)
        self.assertEqual(result["status"],"failed")
        self.assertTrue(result["modelChanged"])
        self.assertFalse(result["follow"])

    def test_real_dispatch_with_forged_schema(self):
        old = agent.schemas
        def forged(*args):
            return old(*args) + old({"files":True,"shell":False})
        with patch.object(agent,"schemas",forged):
            # The child confirms the drift, then attempts the forbidden operations.
            self.run_one(self.start("chat","schema drift"),"chat")
        self.assertFalse((self.root/"forbidden.txt").exists())

    def test_resume_rejects_changed_review(self):
        item = self.interrupt("plan")
        args=SimpleNamespace(confirm=None,id=None)
        args.confirm=self.resume(item,args)["reviewDigest"]
        args.id=uid()
        with self.store.tx() as db:
            t=workbench.get_task(self.store,db,item["id"])
            t["plan"]="revised"
            tasks.save(db,t)
        with self.assertRaises(Reject):
            self.resume(item,args,"continue")
        self.assertFalse(self.worker.next_task())


class DeviceCenter(unittest.TestCase):
    """Real v2 receipts and host-only task projection. No peer transport or GTK."""
    peer = "a" * 64

    def setUp(self):
        Modes.setUp(self)
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
        self.addCleanup(sys.path.remove, sys.path[0])
        import desktop
        import schedule_runs
        self.runs = schedule_runs
        with self.store.tx() as db:
            db.execute("INSERT INTO peers(id,address,epoch) VALUES(?,?,?)", (self.peer, b"{}", uid()))
            self.remote = self.store.grant(db, self.peer, self.project, "Lab", self.root, True, False)
        identity = self.store.root / "identity"
        identity.write_bytes(bytes(32))
        identity.chmod(0o600)
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        sock.bind(str(self.store.root / host.LOCAL))
        self.w = desktop.Window.__new__(desktop.Window)
        self.w.root, self.w.task, self.w.project = self.store.root, None, None
        self.owner = schedule_runs.device_owner(self.w)
        self.assertIsNotNone(self.owner)
        self.base_request = dict(version=2, projectID=self.project, grantID=self.remote)
        self.request = dict(self.base_request, operation="create", operationID=uid(), text="read device report")
        self.receipt = tasks.Tasks(self.store).handle(self.peer, self.request)["receipt"]
        self.cid, self.rid = self.receipt["conversationID"], self.receipt["runID"]

    def page(self):
        return self.runs.device_page(self.w, self.owner, 0)[0]

    def show(self, item, refresh=False):
        return self.runs.device_detail(self.w, self.owner, item, refresh=refresh)

    def test_disconnect_then_lookup_no_replay(self):
        import base64
        from store import digest
        rpc = tasks.Tasks(self.store)
        queued, = self.page()
        self.assertEqual((queued.task, queued.run, queued.phase), (self.cid, self.rid, "queued"))
        self.assertEqual(rpc.handle(self.peer, self.request)["receipt"], self.receipt)
        with self.assertRaises(Reject):
            rpc.handle(self.peer, dict(self.request, text="different"))
        report = self.root / "report.txt"
        report.write_text("first-首行\nnext")
        before = report.stat()
        with patch.object(agent, "read_tool_file", wraps=agent.read_tool_file) as read, \
                patch.object(agent, "create_file", side_effect=AssertionError) as create, \
                patch.object(agent, "apply_edit", side_effect=AssertionError) as edit:
            self.assertTrue(self.worker.next_task())
            # The initiator lost its reply. Reopen with only a receipt lookup, then progress and result.
            rpc = tasks.Tasks(Store(self.store.root))
            recovered = rpc.handle(self.peer, dict(self.base_request, operation="receipt",
                                                   operationID=self.request["operationID"]))["receipt"]
            self.assertEqual(recovered, self.receipt)
            state = rpc.handle(self.peer, dict(self.base_request, operation="progress", conversationID=self.cid))
            self.assertNotIn("run", state["detail"])
            end = state["detail"]["lastTerminal"]
            self.assertEqual((end["confirmed"], end["outcome"], end["runID"]), (True, "completed", self.rid))
            reply = rpc.handle(self.peer, dict(self.base_request, operation="result",
                                               conversationID=self.cid, runID=self.rid, offset=0))
            data = "first-首行".encode()
            self.assertEqual((reply["offset"], reply["size"], reply["digest"], reply["hasMore"],
                              base64.b64decode(reply["bytes"])), (0, len(data), digest(data), False, data))
            self.assertFalse(self.runs.device_current(self.w, self.owner, (queued,)))
            with self.assertRaises(Reject):
                self.show(queued)
            final, report_view = self.show(queued, refresh=True)
            self.assertEqual(final.phase, "completed")
            self.assertEqual(report_view[0], ((("files.read", "completed"), 1),))
            self.assertEqual(report_view[3:], (data.decode(), False))
            self.assertNotIn("first-首行", repr(final))
            self.assertNotIn("read device report", repr(final))
            self.assertEqual(self.page(), (final,))
            with self.store.tx() as db:
                saved = db.execute("SELECT body FROM tasks WHERE id=?", (self.cid,)).fetchone()[0]
            with patch.object(self.runs, "_device_row", side_effect=Reject("busy")):
                with self.assertRaises(Reject):
                    self.show(final)
            self.assertEqual(self.show(final), (final, report_view))
            with self.store.tx() as db:
                self.assertEqual(db.execute("SELECT body FROM tasks WHERE id=?", (self.cid,)).fetchone()[0], saved)
                self.assertEqual(db.execute("SELECT count(*) FROM receipts").fetchone()[0], 1)
            self.assertFalse(self.worker.next_task())
            read.assert_called_once()
            create.assert_not_called()
            edit.assert_not_called()
        self.assertEqual(report.stat().st_ctime_ns, before.st_ctime_ns)

    def test_filter_before_cap_and_relocate(self):
        # Use a single private fixture transaction for the large history.
        # The original request/receipt and live file execution are tested separately.
        with self.store.tx() as db:
            src = tasks.load(db, self.cid, self.peer)
            retired = uid()
            for index in range(605):
                op = uid()
                # Above all valid history: 201 with an obsolete grant, then 203 bad fingerprints.
                gid = retired if index >= 404 else self.remote
                t = dict(src, id=uid(), grant=gid, run=uid(), phase="completed", version=1,
                         updated=src["updated"] + index + 1)
                db.execute("INSERT INTO tasks VALUES(?,?,?,?,?,?,?,?)", (
                    t["id"], self.peer, self.project, gid, t["run"], t["phase"], t["updated"], encode(t)))
                fingerprint = tasks.fingerprint_request(dict(self.request, grantID=gid, operationID=op))
                db.execute("INSERT INTO receipts VALUES(?,?,?,?,?)", (
                    self.peer, op, gid, "wrong" if 201 <= index < 404 else fingerprint,
                    encode(dict(self.receipt, operationID=op, conversationID=t["id"], runID=t["run"]))))
            db.execute("INSERT INTO receipts VALUES(?,?,?,?,?)", (self.peer, uid(), self.remote, "bad", b"{"))
        def page(offset, target=None):
            return self.runs.device_page(self.w, self.owner, offset, target)
        # Two checks outside SQLite, then interrupt the aggregate before the
        # first row. A subsequent page must acquire its own transaction normally.
        import sqlite3
        stop = threading.Event()
        with patch.object(stop, "is_set", side_effect=(False, False, True)), \
                patch.object(self.runs, "_device_row") as projected:
            with self.assertRaises(sqlite3.OperationalError) as error:
                self.runs.device_page(self.w, self.owner, 0, cancel=stop)
            self.assertEqual(error.exception.sqlite_errorcode, sqlite3.SQLITE_INTERRUPT)
            projected.assert_not_called()

        original = self.runs._device_row

        def cancel_after_row(*args):
            try:
                return original(*args)
            finally:
                stop.set()

        with patch.object(self.runs, "_device_row", side_effect=cancel_after_row) as projected:
            with self.assertRaises((Reject, sqlite3.OperationalError)) as error:
                self.runs.device_page(self.w, self.owner, 0, cancel=stop)
            self.assertEqual(projected.call_count, 1)
            if isinstance(error.exception, sqlite3.OperationalError):
                self.assertEqual(error.exception.sqlite_errorcode, sqlite3.SQLITE_INTERRUPT)
            else:
                self.assertEqual(error.exception.args, ("cancelled",))
        rows, more, start, capped = page(0)
        self.assertEqual((len(rows), more, start, capped), (12, True, 0, False))
        last, more, start, capped = page(192)
        self.assertEqual((len(last), more, start, capped), (8, False, 192, True))
        self.assertFalse(set(rows).intersection(last))
        pin = page(12)[0][0]
        with self.store.tx() as db:
            t = tasks.load(db, pin.task, self.peer)
            with patch("tasks.now", return_value=src["updated"]+900):
                tasks.save(db, t)
        moved, _, start, _ = page(12, pin)
        self.assertEqual(start, 0)
        self.assertTrue(moved[0].same_task(pin))
        with self.store.tx() as db:
            db.execute("DELETE FROM tasks WHERE id IN (?,?)", (last[0].task, last[1].task))
        boundary = page(192)
        self.assertEqual((len(boundary[0]), *boundary[1:]), (8, False, 192, False))
        with self.store.tx() as db:
            db.execute("DELETE FROM tasks WHERE id<>?", (self.cid,))
        self.assertEqual(page(192)[2:], (0, False))
        self.assertEqual(page(0)[0][0].task, self.cid)

    def test_no_create_evidence_no_row(self):
        old, = self.page()
        with self.store.tx() as db:
            db.execute("DELETE FROM receipts")
        self.assertFalse(self.page())
        self.assertFalse(self.runs.device_current(self.w, self.owner, (old,)))
        with self.assertRaises(Reject):
            self.show(old)
        for state in ("unknown", "pending", "rejected", "accepted"):
            with self.store.tx() as db:
                # Even a well-formed accepted receipt needs the exact create fingerprint.
                db.execute("INSERT OR REPLACE INTO receipts VALUES(?,?,?,?,?)", (
                    self.peer, old.operation, self.remote, old.request_hash if state != "accepted" else "0"*64,
                    encode(dict(self.receipt, state=state))))
            self.assertFalse(self.page())
        with self.store.tx() as db:
            db.execute("UPDATE receipts SET hash=?,body=?", (old.request_hash, encode(dict(
                self.receipt, response=dict(version=1, kind="stop")))))
        self.assertFalse(self.page())

    def test_revocation_and_same_name_regrant(self):
        row, = self.page()
        self.assertTrue(self.runs.device_current(self.w, self.owner, (row,)))
        with self.store.tx() as db:
            self.store.revoke(db, self.peer, self.project)
            new = self.store.grant(db, self.peer, self.project, "Lab", self.root, True, False)
        op = dict(self.request, operationID=uid(), grantID=new)
        replacement = tasks.Tasks(self.store).handle(self.peer, op)["receipt"]
        self.assertFalse(self.runs.device_current(self.w, self.owner, (row,)))
        with self.assertRaises(Reject):
            self.show(row, refresh=True)
        other, = self.page()
        self.assertEqual(other.task, replacement["conversationID"])
        self.assertFalse(row.same_task(other))
        self.root.rename(self.base / "retired")
        self.root.mkdir()
        self.assertFalse(self.page())
        with self.assertRaises(Reject):
            self.show(other)

    def test_stale_card_restart_and_failure(self):
        from store import now
        call = uid()
        with self.store.tx() as db:
            t = tasks.load(db, self.cid, self.peer)
            t.update(phase="waiting", expires=now()+240, card=dict(pendingApproval=dict(
                runID=self.rid, conversationID=self.cid, workspaceID=self.project,
                canAllow=True, changesState=True, callID=call, toolName="files.edit", text="hidden command")))
            tasks.save(db, t)
        old, = self.page()
        self.assertEqual(old.phase, "approval")
        self.assertEqual(self.show(old)[1][1], "reviewApproval")
        self.assertNotIn("hidden command", repr(self.show(old)))
        with patch("store.now", return_value=t["expires"]):
            self.assertEqual(self.show(old, refresh=True)[1][1], "expired")
            self.assertFalse(self.runs.device_current(self.w, self.owner, (old,)))
        self.worker.recover()
        interrupted, details = self.show(old, refresh=True)
        self.assertEqual((interrupted.phase, details[1], details[3]), ("interrupted", "serviceRestarted", None))
        with self.assertRaises(Reject):
            self.show(old)
        self.assertFalse(self.worker.next_task())
        # A different accepted task fails. Keep the interruption above immutable.
        other = tasks.Tasks(self.store).handle(self.peer, dict(self.request, operationID=uid()))["receipt"]
        with self.store.tx() as db:
            t = tasks.load(db, other["conversationID"], self.peer)
            t.update(reason="private diagnostic", output="unconfirmed output", uncertain=[dict(tool="files.edit")])
            tasks.finish(db, t, "failed")
        failed, = [r for r in self.page() if r.task == other["conversationID"]]
        self.assertEqual(self.show(interrupted)[0], interrupted)
        view = self.show(failed)
        self.assertEqual((failed.phase, view[1][1], view[1][3]), ("failed", "unknownEffect", None))
        self.assertNotIn("private diagnostic", repr(view))
        self.assertNotIn("unconfirmed output", repr(view))

    def open_center(self):
        from unittest.mock import Mock
        import schedule_panel
        ui = Mock()
        ui.tr = lambda en, zh: en
        w = self.w
        w.center, w.center_scope, w.generation = True, None, 1
        w.temp = w.archived = w.busy = w.closed = False
        w.state = dict(platform="linux")
        w.selection = Mock(device_owner=self.owner, scope=("all",), editing=False, applying=False)
        w.selection.current_scope.return_value = w.selection.scope
        w.inspector = Mock()
        w.flush = Mock(return_value=True)
        w.modal = Mock(return_value=(Mock(), Mock()))
        pending = []
        ui.box.side_effect = lambda *a, **kwargs: Mock()
        ui.button.side_effect = lambda *a, **kwargs: Mock()
        ui.margins.side_effect = lambda box, n: box
        w.async_call = lambda work, done: pending.append((work(), done))
        schedule_panel.show_followups(w, ui, devices=True)
        return ui, pending

    def test_arriving_page_cannot_reveal_a_revoked_task(self):
        ui, pending = self.open_center()
        value, done = pending.pop()
        self.assertEqual(value[0][0].task, self.cid)
        with self.store.tx() as db:
            self.store.revoke(db, self.peer, self.project)
        done(value)
        ui.button.assert_not_called()
        ui.clear.assert_called()
        ui.label.return_value.set_text.assert_called_with("Device tasks unavailable.")

    def test_visible_task_changes_then_revoked_and_old_click(self):
        from unittest.mock import Mock
        ui, pending = self.open_center()
        button = Mock()
        button.get_root.return_value = self.w.modal.return_value[0]
        ui.button.side_effect = lambda title, *a, **kw: button if title == "Lab" else Mock()
        value, done = pending.pop()
        done(value)
        poll = ui.glib.timeout_add.call_args.args[1]
        click = button.connect.call_args.args[1]
        # A refresh queued behind another job must never open the DB once
        # navigation consumes the original row, even if the job still starts.
        submit = self.w.async_call
        self.w.async_call = lambda work, done: pending.append((work, done))
        poll()
        late, finish = pending.pop()
        self.w.async_call = submit
        click(button)
        with patch.object(self.runs, "Store") as store:
            with self.assertRaises(Reject) as error:
                late()
            self.assertEqual(error.exception.args, ("cancelled",))
            store.assert_not_called()
        ui.clear.reset_mock()
        finish(value)
        ui.clear.assert_not_called()
        stack = ui.gtk.Stack.return_value
        stack.set_visible_child_name.assert_called_with("detail")
        with self.store.tx() as db:
            t = tasks.load(db, self.cid, self.peer)
            t.update(reason="providerFailure", output="partial text")
            tasks.finish(db, t, "failed")
        poll()
        self.assertTrue(any(c.args[0] == "The model request failed." for c in ui.label.call_args_list))
        self.assertFalse(any("partial text" in c.args[0] for c in ui.label.call_args_list))
        detail = next(c.args[0] for c in stack.add_named.call_args_list if c.args[1] == "detail")
        ui.clear.reset_mock()
        with self.store.tx() as db:
            self.store.revoke(db, self.peer, self.project)
        poll()
        ui.clear.assert_any_call(detail)
        stack.set_visible_child_name.assert_called_with("list")
        ui.label.reset_mock()
        click(button)
        ui.label.assert_not_called()
        self.assertFalse(self.worker.next_task())
        with self.store.tx() as db:
            self.assertEqual(db.execute("SELECT phase FROM tasks WHERE id=?", (self.cid,)).fetchone()[0], "failed")
            self.assertEqual(db.execute("SELECT count(*) FROM receipts").fetchone()[0], 1)

    def test_two_operations_keep_identity_and_filter_private_output(self):
        second = tasks.Tasks(self.store).handle(self.peer, dict(self.request, operationID=uid()))["receipt"]
        first, other = sorted(self.page(), key=lambda item: item.task != self.cid)
        self.assertEqual(other.task, second["conversationID"])
        self.assertFalse(first.same_task(other))
        with self.assertRaises(Reject):
            self.show(first._replace(run=other.run), refresh=True)
        with self.store.tx() as db:
            t = tasks.load(db, self.cid, self.peer)
            t.update(output="visible prefix" + "字"*4100 + "\nAuthorization: synthetic")
            tasks.finish(db, t, "completed")
        self.assertEqual(self.show(first, refresh=True)[1][3], "")
        self.assertEqual(self.show(other)[0], other)
        with self.store.tx() as db:
            self.store.update(db, executor=False)
        self.assertIsNone(self.runs.device_owner(self.w))
        self.assertFalse(self.runs.device_current(self.w, self.owner, (other,)))
        with self.assertRaises(Reject):
            self.show(other)

    def test_question_epoch_and_local_only(self):
        from store import now
        with self.store.tx() as db:
            t = tasks.load(db, self.cid, self.peer)
            q = dict(requestID=uid(), conversationID=self.cid, runID=self.rid, state="awaitingAnswer",
                     questions=[dict(questionID=uid(), revision=1, allowsFreeText=True,
                                     options=[], status="pending", answerSensitivity="ordinary")])
            t.update(phase="waiting", expires=now()+240, card=dict(pendingQuestion=q))
            tasks.save(db, t)
        row, = self.page()
        self.assertEqual(self.show(row)[1][1], "reviewQuestion")
        with self.store.tx() as db:
            q["runID"] = uid()
            tasks.save(db, t)
        self.assertEqual(self.show(row, refresh=True)[1][1], "unconfirmed")
        with self.store.tx() as db:
            db.execute("UPDATE peers SET epoch=?", (uid(),))
        with self.assertRaises(Reject):
            self.show(row, refresh=True)
        with self.store.tx() as db:
            t.update(localOnly=True, grantPeer=self.peer)
            tasks.save(db, t)
        self.assertFalse(self.page())


if __name__ == "__main__":
    unittest.main()
