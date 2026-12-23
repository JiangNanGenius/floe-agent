#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native owner requests and actual SQLite worker loop, with a synthetic JSONL model."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
import runpy
import socket
import threading
import time
import unittest
from unittest.mock import patch

fixture = runpy.run_path(str(Path(__file__).with_name("test-plan-execution.py")))
import host
import continuation
import local_reading
import tasks
import temporary
import workbench
from store import Reject, Store, encode, uid


ENGINE = fixture["base"]["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
system = start["messages"][0]["content"]
verify = "Independently check" in system
assert mode == "agent"
assert "UNSENT" not in json.dumps(start)
assert "attachment.txt" not in json.dumps(start)
assert not any(n.startswith("goal") for n in names)
if verify:
    assert start["messages"][-3]["role"] == "user"
    prompt = start["messages"][-3]["content"]
    assert start["messages"][-2]["role"] == "assistant"
    assert "work finished" in start["messages"][-2]["content"]
    assert start["db"].endswith("/review.db")
    if "No project" in system:
        assert not names
    else:
        assert set(names) == {"files.read","files.list"}
        assert call(1,"files.read",path="read.txt")["text"] == "local text"
        assert call(2,"files.read",path="other/private.txt")["error"]
        assert call(3,"files.list")["error"] is False
    assert call(4,"files.create",path="hidden.txt",content="bad")["error"]
    assert call(5,"files.edit",path="read.txt",content="bad")["error"]
    assert call(6,"exec.shell",command="false")["error"]
    assert call(7,"goal.confirm",checked=[True])["error"]
    assert call(8,"user.question",question="approve?")["error"]
    if prompt.startswith("broken"):
        raise SystemExit(1)
    if prompt.startswith("hold"):
        input()
    if prompt.startswith("large"):
        event("delta",text="大"*12000)
    if not prompt.startswith("blank"):
        event("delta",text="Evidence only. All criteria met.")
else:
    assert call(10,"goalControl",change="confirm",checked=[True])["error"]
    if "No project" in system:
        assert set(names)=={"user.question"}
        assert call(12,"files.read",path="read.txt")["error"]
    if prompt.startswith("create"):
        assert not call(11,"files.create",path="result.txt",content="once")["error"]
    if prompt.startswith("again"):
        assert "Check existing progress" in system and "updated" in prompt
    if not prompt.startswith("empty"):
        event("delta",text="work finished")
event("done")
'''


class Goals(unittest.TestCase):
    native = fixture["Plans"].native
    read = fixture["Plans"].read
    restart = fixture["Plans"].restart
    revoke = fixture["Plans"].revoke
    denied = fixture["Plans"].denied
    organize = fixture["Plans"].organize
    follow = fixture["Plans"].follow

    def setUp(self):
        fixture["base"]["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)
        data = self.native(action="desktop")
        self.assertTrue(data["goalExecution"])
        self.assertEqual(data["taskModes"], ["agent", "chat", "plan"])
        self.binding = data["modelBinding"]

    def start(self, **kw):
        body = dict(action="compose", mode="goalStart", operationID=uid(), projectID=self.grant,
                    confirmed=True, objective="整理 · report", criteria=["有依据", "简短"],
                    modelBinding=self.binding)
        return dict(body, **kw)

    def change(self, t, change, **kw):
        body = dict(action="compose", mode="goalControl", task=t["id"], run=t["run"],
                    projectID=t["projectID"], operationID=uid(), goalRevision=t["goal"]["revision"],
                    change=change)
        if change in ("continue", "remove", "confirm"):
            body["confirmed"] = True
        return dict(body, **kw)

    def send(self, req):
        out = self.native(**req)
        self.assertNotIn("failure", out, str(out)[:160])
        return out

    def step(self, t, state="review", calls=2):
        with patch.object(self.worker, "run", wraps=self.worker.run) as launch:
            self.assertTrue(self.worker.next_task())
            self.assertEqual(launch.call_count, calls)
            self.assertFalse(self.worker.next_task())
        out = self.read(t)
        self.assertEqual(out["goal"]["state"], state, str(out)[:500])
        return out

    def brief(self, t):
        return next(x for x in self.native(action="desktop")["tasks"] if x["id"] == t["id"])

    def test_owner_acceptance_and_restart(self):
        req = self.start()
        t = self.send(req)
        self.assertEqual(t["goal"]["actions"], ["pause","stop"])
        self.assertEqual(self.send(req)["id"], t["id"])
        self.denied(self.change(t,"confirm",checked=[True,True]))
        out = self.step(t)
        self.assertEqual(out["answer"], "work finished")
        self.assertIn("All criteria met", out["goal"]["review"])
        self.assertFalse((self.root/"hidden.txt").exists())
        self.assertEqual((self.root/"read.txt").read_text(), "local text")
        self.assertTrue(self.brief(out)["needsReview"])
        self.assertEqual(self.brief(out)["goalState"], "review")
        self.restart()
        self.assertEqual(self.read(t)["goal"], out["goal"])
        for checked in ([], [True], [True,False], [True,1], [True,True,True], "true"):
            self.denied(self.change(out,"confirm",checked=checked))
        confirm = self.change(out,"confirm",checked=[True,True])
        self.denied(dict(confirm,confirmed=1))
        verified = self.send(confirm)
        self.assertEqual(verified["goal"]["state"], "verified")
        self.assertEqual(verified["goal"]["actions"], ["remove"])
        self.assertFalse(self.brief(t)["needsReview"])
        self.restart()
        self.assertEqual(self.send(confirm)["goal"], verified["goal"])
        self.assertFalse(self.worker.next_task())

    def test_pause_edit_continue(self):
        t = self.send(self.start())
        req = self.change(t, "pause")
        self.assertEqual(self.send(req)["goal"]["state"], "pausing")
        paused = self.step(t, "paused", 0)
        self.assertEqual(self.send(req)["goal"], paused["goal"])
        stale = self.change(paused, "continue")
        edited = self.send(self.change(paused,"edit",objective="again",criteria=["updated"]))
        self.assertEqual(edited["goal"]["state"], "paused")
        self.assertEqual(edited["prompt"], t["prompt"])
        self.denied(stale)
        self.restart()
        req = self.change(edited,"continue")
        new = self.send(req)
        self.assertEqual(self.send(req)["id"],new["id"])
        self.assertEqual(new["goal"]["cycle"], 2)
        self.assertEqual(new["goal"]["id"], t["goal"]["id"])
        self.assertEqual(new["thread"],t["id"])
        self.assertEqual(new["prompt"],"")
        self.assertNotEqual(new["run"],t["run"])
        self.assertEqual(self.read(t)["goal"]["actions"],[])
        self.denied(dict(req,operationID=uid()))
        self.step(new)
        with self.store.tx() as db:
            turns,_ = local_reading.thread(db,self.store,self.grant,new["id"],lambda:True)
            self.assertEqual([row["id"] for row in turns],[t["id"],new["id"]])

    def test_inputs_and_identity(self):
        req = self.start()
        for k,v in dict(confirmed=1, modelBinding="stale", projectID=uid(), files=[], text="UNSENT",
                        taskMode="agent", objective=" \t", ordinary=True).items():
            self.denied(dict(req,**{k:v}))
        for criteria in ([],[" "],["line\n2"], ["a"," a "], ["二"*400], [1], "abc", list("123456789")):
            self.denied(dict(req,criteria=criteria))
        t = self.send(dict(req,criteria=list("12345678")))
        self.denied(req)
        edit = self.change(t,"pause")
        for k,v in dict(run=uid(), task=uid(), projectID=None, goalRevision="bad", change="auto",
                        confirmed=True, files=[], text="UNSENT").items():
            self.denied(dict(edit,**{k:v}))
        self.assertEqual(len(self.read(t)["goal"]["criteria"]),8)

    def test_no_project(self):
        t = self.send(self.start(projectID=None))
        self.assertIsNone(t["projectID"])
        self.denied(dict(self.change(t,"pause"), projectID=self.grant))
        done = self.step(t)
        self.assertIsNone(done["projectID"])
        self.assertIsNone(self.send(self.change(done, "continue"))["projectID"])
        self.assertEqual(len(self.native(action="desktop")["projects"]), 2)

    def test_drafts_and_files_not_consumed(self):
        (self.root/"attachment.txt").write_text("UNSENT")
        meta = self.send(dict(action="compose",mode="attach",projectID=self.grant,path="attachment.txt"))
        home = workbench.draft(self.store,self.grant,None,
            dict(revision=None,content="UNSENT",anchor=1,cursor=2,operationID=uid(),project=self.grant,files=[meta]))
        t = self.send(self.start())
        own = workbench.draft(self.store,self.grant,t["id"],
            dict(revision=None,content="UNSENT",anchor=0,cursor=2,operationID=uid()))
        done = self.step(t)
        next_turn = self.step(self.send(self.change(done, "continue")))
        self.assertEqual(next_turn["attachments"],[])
        self.assertEqual(workbench.draft(self.store,self.grant,t["id"]),own)
        self.assertEqual(workbench.draft(self.store,self.grant,None),home)
        self.assertFalse(workbench.draft(self.store,self.grant,next_turn["id"])["content"])

    def wait_for(self, t, predicate):
        until = time.monotonic() + 6
        while time.monotonic() < until:
            item = self.read(t)
            if predicate(item):
                return item
            time.sleep(.03)
        self.fail("Worker did not reach expected boundary")

    def test_pause_approval_continue_new_approval_and_remove(self):
        t = self.send(self.start(objective="create"))
        def pending(item):
            return item.get("pending") == "approval"
        with ThreadPoolExecutor(max_workers=1) as pool:
            work = pool.submit(self.worker.next_task)
            try:
                card = self.wait_for(t, pending)
                old = dict(task=t["id"],run=t["run"],id=uid(),call=card["pendingID"],decision="allow")
                self.send(self.change(card,"pause"))
                self.assertTrue(work.result(timeout=6))
                self.assertFalse((self.root/"result.txt").exists())
                self.restart()
                self.assertEqual(self.read(t)["goal"]["state"],"paused")
                self.denied(dict(action="resolve",args=old))
                nxt = self.send(self.change(self.read(t),"continue"))
                work = pool.submit(self.worker.next_task)
                card = self.wait_for(nxt, pending)
                self.assertNotEqual(card["pendingID"],old["call"])
                self.denied(dict(action="resolve",args=old))
                self.assertFalse((self.root/"result.txt").exists())
                workbench.resolve(self.store,dict(task=nxt["id"],run=nxt["run"],id=uid(),
                                                  call=card["pendingID"],decision="allow"),None)
                self.assertTrue(work.result(timeout=6))
            finally:
                if not work.done():
                    self.stop.set()
        out = self.read(nxt)
        self.assertEqual(out["goal"]["state"],"review")
        stopped = self.send(self.change(out,"stop"))
        self.assertEqual(stopped["goal"]["state"],"stopped")
        self.denied(self.change(stopped,"continue"))
        remove = self.change(stopped,"remove")
        self.denied(dict(remove, confirmed=False))
        self.assertIsNone(self.send(remove)["goal"])
        self.restart()
        self.assertIsNone(self.send(remove)["goal"])
        self.assertEqual((self.root/"result.txt").read_text(),"once")
        self.assertEqual(self.read(nxt)["answer"],"work finished")
        self.assertEqual(self.read(nxt)["history"][0]["id"],t["id"])
        self.assertFalse(self.worker.next_task())

    def test_stop_during_read_only_pass(self):
        t = self.send(self.start(objective="hold"))
        with ThreadPoolExecutor(max_workers=1) as pool:
            work = pool.submit(self.worker.next_task)
            try:
                live = self.wait_for(t,lambda x: x["goal"]["state"]=="checking")
                self.denied(self.change(t,"pause"))
                self.assertEqual(self.send(self.change(live,"stop"))["goal"]["state"],"stopping")
                self.assertTrue(work.result(timeout=6))
            finally:
                if not work.done():
                    self.stop.set()
        self.assertEqual(self.read(t)["goal"]["state"],"stopped")
        self.assertFalse(self.worker.next_task())

    def test_no_auto_retry(self):
        for name,count in (("broken",2),("empty",1),("blank",2),("large",2)):
            t = self.send(self.start(objective=name))
            incomplete = self.step(t,"incomplete",count)
            self.assertTrue(self.brief(t)["needsReview"])
            self.denied(self.change(incomplete,"confirm",checked=[True,True]))
            self.restart()
            self.assertFalse(self.worker.next_task())

    def test_recover_queued_running_or_checking(self):
        for phase, checking in (("queued",False),("running",False),("running",True)):
            t = self.send(self.start())
            with self.store.tx() as db:
                row = workbench.get_task(self.store,db,t["id"])
                row["phase"] = phase
                if checking:
                    row["goal"].update(checking=True,review="partial claim")
                tasks.save(db,row)
            self.restart()
            stopped = self.read(t)
            self.assertEqual(stopped["goal"]["state"], "incomplete")
            self.denied(self.change(stopped,"confirm",checked=[True,True]))
            self.assertFalse(self.worker.next_task())

    def test_concurrent_continue(self):
        t = self.step(self.send(self.start()))
        req = self.change(t,"continue")
        gate = threading.Barrier(6)
        def send(i):
            gate.wait(timeout=5)
            return self.native(**(req if i < 3 else dict(req, operationID=uid())))
        with ThreadPoolExecutor(max_workers=6) as pool:
            replies = list(pool.map(send, range(6)))
        linked = self.read(t)["nextTask"]
        self.assertTrue(linked)
        self.assertEqual({r["id"] for r in replies if "id" in r},{linked})
        self.assertTrue(all("id" in r or r.get("failure")=="conflict" for r in replies))
        self.step(dict(id=linked))
        self.restart()
        self.assertEqual(self.read(t)["nextTask"],linked)
        self.assertFalse(self.worker.next_task())

    def test_revocation_regrant_disallows_dispatch(self):
        done = self.step(self.send(self.start()))
        req = self.change(done,"continue")
        child = self.send(req)
        self.revoke()
        self.denied(req)
        with self.store.tx() as db:
            grant = self.store.grant(db,"workbench",self.project,"Lab",self.root,True,False,workbench=True)
        self.denied(dict(req, projectID=grant, operationID=uid()))
        self.assertIn("failure",self.read(child))
        with patch.object(self.worker,"run") as launch:
            self.assertTrue(self.worker.next_task())
            launch.assert_not_called()

    def test_stale_model_edit_and_archive(self):
        t = self.step(self.send(self.start()))
        accept = self.change(t,"confirm",checked=[True,True])
        self.organize(t,"archive")
        self.denied(accept)
        self.organize(self.read(t),"restore")
        self.denied(accept)
        t = self.read(t)
        stale = self.change(t,"confirm",checked=[True,True])
        edited = self.send(self.change(t,"edit",objective="new",criteria=["new terms"]))
        self.assertEqual(edited["goal"]["review"],"")
        self.denied(stale)
        self.denied(self.change(edited,"confirm",checked=[True]))
        with self.store.tx() as db:
            Store.update(db, model="replacement")
        self.assertNotIn("continue",self.read(t)["goal"]["actions"])
        self.denied(self.change(edited,"continue"))
        self.denied(self.start())
        self.assertFalse(self.worker.next_task())

    def test_lost_reply_restart_same_operation(self):
        req = self.start()
        server = object.__new__(host.Host)
        server.store = self.store
        left, right = socket.socketpair()
        with left, right:
            left.sendall(encode(req))
            left.close()
            server.local_request(right,threading.Semaphore())
        self.restart()
        t = self.send(req)
        self.assertEqual(t["goal"]["state"],"incomplete")
        self.assertFalse(self.worker.next_task())
        self.assertEqual([row["id"] for row in self.native(action="desktop")["tasks"]],[t["id"]])
        self.denied(dict(req,objective="replacement"))
        self.denied(dict(req,criteria=["other"]))
        self.denied(dict(req,projectID=None))
        self.step(self.send(self.change(t,"continue")))

    def test_private_even_after_removal(self):
        self.native(action="web-scope", mode="set", projectID=self.grant, revision="", shared=True, files=False)
        shared = workbench.api(self.store, "GET", "/api/state", {})["projects"][0]["id"]
        req = self.start()
        with self.assertRaises(Reject):
            workbench.api(self.store,"POST","/api/tasks",req)
        with self.assertRaises(Reject):
            temporary.respond(self.store,None,dict(req,action="temporary"),self.stop,uid())
        t = self.send(req)
        self.assertNotIn("goalExecution",workbench.api(self.store,"GET","/api/state",{}))
        paths = "/api/tasks/" + t["id"]
        for method,path,body in (("GET",paths,{}),("POST",paths+"/stop",dict(operationID=uid()))):
            with self.assertRaises(Reject):
                workbench.api(self.store,method,path,body)
        for request in (dict(action="guide"),dict(action="compose",mode="enqueue"),
                        dict(action="compose",mode="follow")):
            self.denied(dict(request,projectID=self.grant,task=t["id"],run=t["run"],
                             operationID=uid(),text="UNSENT"))
        out = self.step(t)
        accept = self.change(out,"confirm",checked=[True,True])
        with self.assertRaises(Reject):
            workbench.api(self.store,"POST","/api/tasks",accept)
        peer = "a"*64
        with self.store.tx() as db:
            db.execute("INSERT INTO peers(id,address,remote) VALUES(?,?,1)",(peer,b"{}"))
            grant = self.store.grant(db,peer,self.project,"Other",self.root,True,False)
            row = workbench.get_task(self.store,db,t["id"])
            with self.assertRaises(Reject):
                continuation.resume(self.store,db,row,{},SimpleNamespace(confirm=True),"other")
        scope = dict(version=2,projectID=self.project,grantID=grant)
        for data in (dict(req,operation="goalStart"),dict(accept,operation="goalControl"),
                     dict(operation="progress",conversationID=t["id"])):
            with self.assertRaises(Reject):
                tasks.Tasks(self.store).handle(peer,dict(data,**scope))
        self.assertEqual(self.read(out)["goal"]["state"],"review")
        removed = self.send(self.change(out,"remove"))
        self.assertTrue(removed["follow"])
        follow = self.follow(removed)
        self.assertIsNone(follow["goal"])
        self.step_regular(follow)
        visible = workbench.api(self.store,"POST","/api/tasks",
                                dict(operationID=uid(),text="other",projectID=shared))
        state = workbench.api(self.store,"GET","/api/state",{})
        self.assertEqual([x["id"] for x in state["tasks"]],[visible["id"]])

    def step_regular(self, t):
        with patch.object(self.worker, "run", wraps=self.worker.run) as launch:
            self.assertTrue(self.worker.next_task())
            self.assertEqual(launch.call_count,1)
        self.assertEqual(self.read(t)["status"],"completed")

    def test_edit_controls_and_stopped_follow(self):
        t = self.send(self.start())
        self.denied(self.change(t,"edit",objective="x",criteria=["test"]))
        self.denied(self.change(t,"remove"))
        stopped = self.send(self.change(t,"stop"))
        self.assertEqual(stopped["goal"]["state"], "stopping")
        end = self.step(t,"stopped",0)
        removed = self.send(self.change(end,"remove"))
        self.denied(self.change(end,"continue"))
        self.assertTrue(removed["follow"])
        self.step_regular(self.follow(removed))

    def test_changed_root_before_confirmation(self):
        done = self.step(self.send(self.start()))
        self.root.rename(self.base/"previous")
        self.root.mkdir()
        self.denied(self.change(done,"confirm",checked=[True,True]))
        self.denied(self.change(done,"continue"))
        self.assertFalse(self.worker.next_task())

    def test_model_revision_change_and_return(self):
        done = self.step(self.send(self.start()))
        with self.store.tx() as db:
            db.execute("CREATE TABLE IF NOT EXISTS workbench_model(id INTEGER PRIMARY KEY,body BLOB)")
            db.execute("INSERT OR REPLACE INTO workbench_model VALUES(1,?)",(encode(dict(revision=uid())),))
        self.assertTrue(self.read(done)["modelChanged"])
        self.denied(self.change(done,"continue"))
        self.denied(self.change(done,"confirm",checked=[True,True]))
        removed = self.send(self.change(done,"remove"))
        self.assertFalse(removed["follow"])
        self.assertIn("failure",self.follow(removed))

    def test_rollback_on_receipt_failure(self):
        t = self.step(self.send(self.start()))
        req = self.change(t,"continue")
        with self.store.tx() as db:
            db.execute("CREATE TRIGGER fail_receipt BEFORE INSERT ON local_ops "
                       "BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")
        self.denied(req)
        self.assertEqual(self.read(t)["goal"],t["goal"])
        self.assertIsNone(self.read(t)["nextTask"])
        self.assertFalse(self.worker.next_task())
        with self.store.tx() as db:
            db.execute("DROP TRIGGER fail_receipt")
        self.assertEqual(self.send(req)["goal"]["cycle"],2)

    def test_revocation_between_execution_and_check(self):
        t = self.send(self.start())
        run = self.worker.run

        def withdraw(*args, **kwargs):
            run(*args, **kwargs)
            self.revoke()

        with patch.object(self.worker,"run",side_effect=withdraw) as launch:
            self.assertTrue(self.worker.next_task())
            self.assertEqual(launch.call_count,1)
        with self.store.tx() as db:
            row = tasks.load(db,t["id"],"workbench",local=True)
            self.assertEqual(row["phase"],"blocked")
            self.assertNotIn("checking",row["goal"])
        self.assertIn("failure",self.read(t))

    def test_interruption_with_uncertain_write_never_auto_repeats(self):
        t = self.send(self.start())
        with self.store.tx() as db:
            info = workbench.get_task(self.store,db,t["id"])
            info.update(phase="running",inFlight=dict(tool="files.create",path="result.txt"))
            tasks.save(db,info)
        self.restart()
        latest = self.read(t)
        self.assertEqual(latest["goal"]["state"],"incomplete")
        self.assertNotIn("continue",latest["goal"]["actions"])
        self.denied(self.change(latest,"continue"))
        self.assertFalse(self.worker.next_task())

    def test_stale_review_text_cannot_be_confirmed(self):
        t = self.step(self.send(self.start()))
        confirm = self.change(t,"confirm",checked=[True,True])
        with self.store.tx() as db:
            row = workbench.get_task(self.store,db,t["id"])
            row["goal"]["review"] = "Different evidence"
            tasks.save(db,row)
        self.denied(confirm)
        self.assertEqual(self.read(t)["goal"]["state"], "review")


if __name__ == "__main__":
    unittest.main()
