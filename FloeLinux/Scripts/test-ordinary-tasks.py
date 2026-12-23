#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the production local socket, SQLite, queue, and Worker with a synthetic JSONL peer."""

import runpy
from pathlib import Path
import threading
import time
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
import agent
import conversation_mode as modes
import desktop_ops
import tasks
import workbench
from store import Reject, Store, encode, uid

# Reuse the existing test harness, including its macOS-only peer teardown.
ENGINE = base["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
assert set(names) == ({"user.question", "plan.submit"} if mode=="plan" else {"user.question"})
assert "No project" in start["messages"][0]["content"]
if prompt == "ask":
    assert call(13,"user.question",question="Choose")["text"] == "answer"
if prompt == "next":
    assert any(m["role"]=="assistant" and "reply" in m["content"] for m in start["messages"])
if prompt == "probe":
    for i,tool in enumerate(["files.read","files.list","files.create","files.edit","exec.shell","deviceTask"]):
        assert call(i,tool)["error"]
if mode == "plan":
    assert not call(15,"plan.submit",plan="Review only")["error"]
event("delta",text=mode+" reply")
event("done")
'''


class Ordinary(unittest.TestCase):
    native = base["Modes"].native

    def setUp(self):
        base["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n"+ENGINE)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants")
        self.initial = set(self.store.root.iterdir())

    def begin(self, value="agent", prompt="hello", **data):
        return desktop_ops.request(self.store, dict(
            mode="start", ordinary=True, projectID=None, files=[], operationID=uid(),
            taskMode=value, text=prompt,
        ) | data)

    def read(self, item):
        return self.native(action="compose",mode="read",task=item["id"])

    def test_empty_grants_and_all_modes(self):
        state=self.native(action="desktop")
        self.assertTrue(state["ordinaryTasks"])
        self.assertFalse(state["projects"])
        self.assertNotIn("notice",state)
        for value in modes.MODES:
            t=self.native(action="compose",mode="start",ordinary=True,projectID=None,files=[],
                          operationID=uid(),text="probe",taskMode=value)
            self.assertIsNone(t["projectID"])
            self.assertTrue(self.worker.next_task())
            out=self.read(t)
            self.assertEqual(out["answer"],value+" reply")
            self.assertEqual(out["plan"],"Review only" if value=="plan" else "")
            self.assertEqual(out["status"],"completed")
        self.assertNotIn(modes.ORDINARY.encode(),encode(self.native(action="desktop")))
        self.assertEqual(set(self.store.root.iterdir()), self.initial)
        with self.store.tx() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM grants").fetchone()[0],0)

    def test_home_draft_follow_and_restart(self):
        saved=workbench.draft(self.store,None,None)
        saved=workbench.draft(self.store,None,None,dict(saved,content="你好",taskMode="chat"))
        data=dict(operationID=saved["operationID"],draftRevision=saved["revision"])
        t=self.begin("chat","你好",**data)
        self.assertEqual(self.begin("chat","你好",**data)["id"],t["id"])
        self.assertFalse(workbench.draft(self.store,None,None)["content"])
        self.worker.next_task()
        other=self.begin()
        d=workbench.draft(self.store,None,t["id"])
        workbench.draft(self.store,None,t["id"],dict(d,content="next"))
        self.store=Store(self.store.root)
        self.assertEqual(workbench.draft(self.store,None,t["id"])["content"],"next")
        self.assertEqual(workbench.draft(self.store,None,other["id"])["content"],"")
        req=dict(task=t["id"],run=t["run"],operationID=d["operationID"],projectID=None,mode="follow",text="next")
        child=desktop_ops.request(self.store,req)
        self.assertEqual(desktop_ops.request(self.store,req)["id"],child["id"])
        self.assertFalse(workbench.draft(self.store,None,t["id"])["content"])
        self.assertIsNone(child["projectID"])
        self.assertEqual(child["history"][0]["prompt"],"你好")
        self.worker.next_task()
        self.worker.next_task()
        self.assertEqual(self.read(child)["answer"],"chat reply")
        self.assertEqual(self.read(t)["nextTask"],child["id"])

    def test_enqueue_guide_search_organize_stop(self):
        t=self.begin("plan","中文")
        req=dict(projectID=None,task=t["id"],run=t["run"],text="next",operationID=uid())
        desktop_ops.request(self.store,dict(req,mode="enqueue"))
        guide=workbench.guide(self.store,dict(req,operationID=uid()))
        self.assertIsNone(guide["projectID"])
        self.worker.next_task()
        child=self.read(dict(id=self.read(t)["nextTask"]))
        self.assertEqual(child["taskMode"],"plan")
        stop=self.native(action="ui",method="POST",path="/api/tasks/"+child["id"]+"/stop",body=dict(operationID=uid()))
        self.assertFalse(stop["canStop"])
        self.worker.next_task()
        self.assertEqual(self.read(child)["status"],"cancelled")
        hits=self.native(action="compose",mode="search",query="中文")["hits"]
        self.assertTrue(hits)
        self.assertTrue(all(h["projectID"] is None for h in hits))
        self.assertTrue(self.native(action="compose",mode="organize",task=child["id"],run=child["run"],
                                 projectID=None,thread=t["id"],metadata=None,change="pin")["ok"])
        self.assertTrue(self.read(child)["pinned"])

    def test_waiting_and_answer(self):
        t=self.begin(prompt="ask")
        worker=threading.Thread(target=self.worker.next_task,daemon=True)
        worker.start()
        try:
            until=time.monotonic()+4
            while time.monotonic()<until:
                card=self.native(action="pending",task=t["id"],project=None)
                if card:
                    break
                time.sleep(.03)
            self.assertIsNone(card["project"])
            self.assertIsNone(card["projectID"])
            args=dict(task=t["id"],run=t["run"],id=uid(),request=card["card"]["pendingQuestion"]["requestID"])
            workbench.resolve(self.store,args,"answer")
            worker.join(4)
            self.assertEqual(self.read(t)["status"],"completed")
        finally:
            self.stop.set()
            worker.join(3)

    def test_web_and_remote_exclusion(self):
        t=self.begin()
        path="/api/tasks/"+t["id"]
        self.assertFalse(workbench.api(self.store,"GET","/api/state",{})["tasks"])
        for method,p,body in (("GET",path,{}),("POST",path+"/stop",dict(operationID=uid())),
                              ("POST","/api/tasks",dict(projectID=None,text="x",operationID=uid(),ordinary=True))):
            with self.assertRaises(Reject):
                workbench.api(self.store,method,p,body)
        peer="b"*64
        with self.store.tx() as db:
            db.execute("INSERT INTO peers(id,address) VALUES(?,?)",(peer,b"{}"))
            grant=self.store.grant(db,peer,self.project,"Demo",self.root,True,False)
        with self.assertRaises(Reject):
            tasks.Tasks(self.store).handle(peer,dict(version=2,operation="progress",projectID=self.project,
                grantID=grant,conversationID=t["id"]))
        self.assertTrue(self.read(t)["canStop"])

    def test_invalid_inputs_and_replay(self):
        op=uid()
        with self.store.tx() as db:
            grant=self.store.grant(db,"workbench",self.project,"Demo",self.root,True,False,workbench=True)
        old=self.begin(projectID=grant,ordinary=False,operationID=op)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants")
        for data in (dict(projectID=grant),dict(projectID=modes.ORDINARY),dict(ordinary=1),
                     dict(ordinary=False),dict(attachments=[{}]),dict(files=[{}]),dict(files=None),dict(operationID=op)):
            with self.assertRaises(Reject):
                self.begin(**data)
        with self.assertRaises(Reject):
            workbench.draft(self.store,None,old["id"])
        with self.assertRaises(Reject):
            desktop_ops.request(self.store,dict(mode="read",task=old["id"],projectID=None))
        self.assertFalse(self.native(action="desktop")["tasks"])
        self.assertFalse(self.native(action="compose",mode="search",query="hello")["hits"])
        self.worker.next_task()
        with self.store.tx() as db:
            self.assertEqual(tasks.load(db,old["id"],"workbench",local=True)["phase"],"blocked")

    def test_schema_drift(self):
        t=self.begin(prompt="probe")
        actual=agent.schemas
        with patch.object(agent,"schemas",lambda *args:actual(dict(files=True,shell=False),True)):
            self.worker.next_task()
        self.assertEqual(self.read(t)["answer"],"agent reply")

    def test_executor_and_scope(self):
        t=self.begin()
        with self.store.tx() as db:
            original=tasks.load(db,t["id"],"workbench",local=True)
            for values in (dict(ordinary=False),dict(grant=uid()),dict(peer="local"),
                           dict(attachments=[{}]),dict(localOnly=False)):
                with self.assertRaises(Reject):
                    modes.is_ordinary(dict(original,**values))
            Store.update(db,executor=False)
        with self.assertRaises(Reject):
            self.begin()
        self.worker.next_task()
        with self.store.tx() as db:
            self.assertEqual(tasks.load(db,t["id"],"workbench",local=True)["phase"],"blocked")


if __name__=="__main__":
    unittest.main()
