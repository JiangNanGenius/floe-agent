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

if __name__ == "__main__":
    unittest.main()
