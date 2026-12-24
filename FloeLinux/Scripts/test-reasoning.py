#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Offline: local socket, persistent drafts, real Worker with a strict protocol peer."""

import runpy
import sys
import unittest
from pathlib import Path

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import move_panel
import desktop_ops
import reasoning
import unsent_drafts
import workbench as wb
from store import Reject, Store, uid

PEER = r"""
import json,sys
r = json.loads(input())
if sys.argv[1:] == ["--reasoning-options"]:
    assert set(r) == {"baseUrl","model","provider"}
    print(json.dumps(["fast","low","high"] if r["model"] == "synthetic" else []))
    sys.exit()
assert r["op"] == "start" and len(sys.argv) == 1
def event(kind, **data):
    print(json.dumps(dict(id=r["id"],v=1,event=kind,**data)), flush=True)
if r.get("answerRecovery"):
    assert not r["tools"] and r["answerRecovery"] == "resume"
    event("delta", text="continued "+r["reasoningEffort"])
    event("done")
else:
    event("delta", text=r.get("reasoningEffort","omitted"))
    event("done", **({"stopReason":"maxTokens"} if r["messages"][-1]["content"]=="short" else {}))
"""


class Reasoning(unittest.TestCase):
    call = base["Modes"].call
    native = base["Modes"].native
    read = base["Modes"].read

    def setUp(self):
        base["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n"+PEER)
        self.state = self.native(action="desktop")
        self.binding = self.state["modelBinding"]

    def choose(self, level, mode="agent", task=None, revision=""):
        return self.call("reasoning", taskMode=mode, reasoningEffort=level,
                         modelBinding=self.binding, revision=revision,
                         task=task and task["id"], run=task and task["run"])

    def start(self, mode="agent", level=None, **extra):
        req = dict(operationID=uid(), text="test", files=[], modelBinding=self.binding, taskMode=mode)
        if level is not None:
            req.update(reasoningEffort=level)
        req.update(extra)
        return self.call("start", **req)

    def run_task(self, t, expected):
        self.assertTrue(self.worker.next_task())
        result = self.read(t)
        self.assertEqual((result["status"],result["answer"]), ("completed", expected))
        return result

    def test_legacy_and_auto_omit_wire_field(self):
        self.assertEqual(self.state["reasoning"]["options"], ["fast","low","high"])
        self.run_task(self.start(), "omitted")
        self.run_task(self.start("chat", "automatic"), "omitted")
        self.choose("high")
        self.run_task(self.start(), "omitted")
        self.assertNotIn("reasoning", wb.api(self.store, "GET", "/api/state", {}))

    def test_unavailable_or_replaced_engine(self):
        task = self.start("chat", "high")
        for output in ('{"event":"error"}','[1]', '["low","extra"]', '["high","high"]', '[]'):
            self.engine.write_text("#!/usr/bin/env python3\nprint("+repr(output)+")\n")
            self.assertNotIn("reasoning", self.native(action="desktop"))
            with self.assertRaises(Reject):
                self.start("chat", "low")
        self.assertTrue(self.worker.next_task())
        self.assertFalse(self.read(task)["answer"])

    def test_scope_and_validation(self):
        for bad in ("medium","maximum","HIGH","",None,True,{},[]):
            with self.assertRaises(Reject):
                self.choose(bad)
        for mode in ("agent","plan"):
            with self.assertRaises(Reject):
                self.choose("fast", mode)
        with self.assertRaises(Reject):
            self.start("chat", "medium")
        with self.assertRaises(Reject):
            self.start("agent", "high")
        self.assertFalse(self.worker.next_task())

    def test_model_setting_revision_and_reopen(self):
        saved = self.choose("high", "plan")
        with self.assertRaises(Reject):
            self.choose("low")
        with Store(self.store.root).tx() as db:
            self.assertEqual(reasoning.preference(db, wb.models.current(db)), ("high",saved["revision"]))
        self.run_task(self.start("agent", "high"),"high")
        self.run_task(self.start("chat", "fast"),"fast")
        self.assertEqual(self.native(action="desktop")["reasoning"],saved)
        self.choose("automatic",revision=saved["revision"])
        self.run_task(self.start("agent", "automatic"),"omitted")

    def test_chat_draft_and_independent_turns(self):
        a = self.run_task(self.start("chat","fast"),"fast")
        b = self.run_task(self.start("chat","high"),"high")
        row = wb.draft(self.store,self.grant,a["id"])
        row = wb.draft(self.store,self.grant,a["id"],dict(row,content="中文",cursor=2,anchor=1))
        self.choose("low","chat",a,row["revision"])
        with self.assertRaises(Reject):
            self.choose("high","chat",a,row["revision"])
        after = wb.draft(Store(self.store.root), self.grant, a["id"])
        self.assertEqual((after["content"], after["cursor"], after["anchor"],after["chatChoice"]["value"]),
                         ("中文",2,1,"low"))
        self.assertNotIn("chatChoice", wb.draft(self.store,self.grant,b["id"]))
        self.assertEqual(self.read(a)["nativeEffort"], "fast")
        child = self.call("follow",task=a["id"],run=a["run"],text="中文",operationID=after["operationID"],
                          modelBinding=self.binding,reasoningEffort="low")
        self.run_task(child, "low")
        self.assertEqual(self.read(b)["nativeEffort"],"high")
        with self.assertRaises(Reject):
            self.choose("low","chat",a,None)

    def test_unsent_exchange_keeps_chat_choice_and_selection(self):
        row = wb.draft(self.store,self.grant,None)
        row = wb.draft(self.store,self.grant,None,dict(row,taskMode="chat",content="draft",cursor=4,anchor=1))
        self.choose("fast","chat",revision=row["revision"])
        row = wb.draft(self.store,self.grant,None)
        unsent_drafts.exchange(self.store,self.grant,row,self.grant)
        key = unsent_drafts.dates(self.store.root,self.grant)[0]
        empty = wb.draft(self.store,self.grant,None)
        self.assertNotIn("chatChoice",empty)
        unsent_drafts.exchange(self.store,self.grant,empty,self.grant,key)
        after = wb.draft(self.store,self.grant,None)
        self.assertEqual((after["content"],after["cursor"],after["anchor"],after["chatChoice"]["value"]),
                         ("draft",4,1,"fast"))

    def test_queue_and_recovery_freeze(self):
        initial = self.choose("high")
        first = self.start("agent","high")
        req = dict(task=first["id"],run=first["run"],operationID=uid(),text="next",
                   modelBinding=self.binding,reasoningEffort="high")
        self.call("enqueue", **req)
        self.choose("low",revision=initial["revision"])
        self.call("enqueue", **req)
        self.run_task(first,"high")
        self.run_task(dict(id=self.read(first)["nextTask"]),"high")
        self.assertFalse(self.worker.next_task())
        t = self.run_task(self.start("chat","high",text="short"),"high")
        self.call("recoverAnswer",task=t["id"], run=t["run"],operationID=uid(),change="resume",
                  revision=t["answerRecovery"]["revision"], confirmed=True)
        self.run_task(t,"highcontinued high")

    def test_movement_preserves_verified_chat_choice(self):
        task = self.run_task(self.start("chat","high"),"high")
        self.choose("fast","chat",task,None)
        row = next(x for x in self.native(action="desktop")["tasks"] if x["id"] == task["id"])
        self.assertTrue(row["canMove"])
        source = move_panel.source(row)
        result = self.native(**source, mode="moveOptions")
        target = next(x for x in result["targets"] if x["id"] is None)
        receipt = self.native(**source, mode="moveThread",operationID=uid(),confirmed=True,
                              destinationID=None,revision=target["revision"])
        self.assertEqual(receipt["task"],task["id"])
        after = wb.draft(self.store,None,task["id"])
        self.assertEqual(after["chatChoice"]["value"], "fast")
        with self.assertRaises(Reject):
            self.choose("low","chat",task,after["revision"])

    def test_plan_and_web_isolation(self):
        self.choose("high")
        plan = self.start("plan","high")
        self.assertEqual(plan["nativeEffort"], "high")
        self.assertNotIn("reasoning",self.native(action="ui",method="GET",path="/api/state",body={}))
        with self.assertRaises(Reject):
            self.call("up",task=plan["id"],run=plan["run"],operationID=uid(),reasoningEffort="low")

    def test_replay_and_changed_binding(self):
        op = uid()
        prior = self.start("chat","high",operationID=op)
        self.assertEqual(prior["id"],self.start("chat","high",operationID=op)["id"])
        with self.assertRaises(Reject):
            self.start("chat","low",operationID=op)
        self.run_task(prior, "high")
        self.choose("high")
        with self.store.tx() as db:
            Store.update(db,model="unknown")
        self.assertNotIn("reasoning",self.native(action="desktop"))
        with self.assertRaises(Reject):
            self.choose("low","chat",prior,None)
        with self.assertRaises(Reject):
            self.start("chat","low")


if __name__ == "__main__":
    unittest.main()
