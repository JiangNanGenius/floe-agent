#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real local Worker, temporary projects and a deterministic child protocol fixture."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import runpy
import sys
import time
import unittest

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Desktop'))
import desktop
from library_panel import Library
import desktop_ops
import workbench as wb
import tasks
from store import Store, Reject, uid

ENGINE = r"""
import json,sys,time
r=json.loads(input())
def emit(event, **kw):
    print(json.dumps(dict(id=r["id"],v=1,event=event,**kw)),flush=True)
m=r["messages"]
action=r.get("answerRecovery")
p=next(v["content"] for v in reversed(m) if v["role"]=="user")
if action:
    assert not r["tools"] and "draft" not in str(m)
    assert m[-1]["role"]==("assistant" if action=="resume" else "user")
    if action=="resume":
        assert m[-1]["content"]=="part"
    else:
        assert "part" not in str(m) and p=="hold"
    if p=="tool":
        emit("tool",name="files.create",callId="bad",arguments={"path":"bad","content":"no"})
    else:
        emit("delta", text="rest")
        emit("done")
else:
    if p=="used":
        emit("tool",name="files.list",callId="1",arguments={"path":"."})
        input()
    if p!="empty":emit("delta",text="part")
    if p=="hold":sys.stdin.readline()
    elif p=="broken":sys.exit(1)
    elif p=="legacy":emit("done")
    else:emit("done",stopReason="maxTokens")
"""


class Recovery(unittest.TestCase):
    call = base["Modes"].call
    start = base["Modes"].start
    read = base["Modes"].read

    def setUp(self):
        base["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)

    def turn(self, prompt="initial", mode="agent"):
        t = self.start(mode, prompt)
        self.assertTrue(self.worker.next_task())
        return self.read(t)

    def req(self, t):
        item = t["answerRecovery"]
        return dict(
            mode="recoverAnswer",
            task=t["id"],
            run=t["run"],
            operationID=uid(),
            change=item["action"],
            revision=item["revision"],
            confirmed=True,
        )

    def test_retry_after_user_stop(self):
        t = self.start("chat", "hold")
        with ThreadPoolExecutor(1) as pool:
            future = pool.submit(self.worker.next_task)
            for _ in range(250):
                if self.read(t)["answer"]:
                    break
                time.sleep(0.02)
            wb.api(
                self.store, "POST", "/api/tasks/" + t["id"] + "/stop", dict(operationID=uid()), native=True
            )
            self.assertTrue(future.result(5))
        t = self.read(t)
        self.assertEqual((t["status"], t["answerRecovery"]["action"]), ("cancelled", "retry"))
        next_run = self.call(**self.req(t))
        self.assertNotEqual(next_run["run"], t["run"])
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(t)["answer"], "part\n\nrest")

    def test_resume_once_and_draft(self):
        t = self.turn()
        self.assertEqual(t["answerRecovery"]["action"], "resume")
        saved = wb.draft(self.store, self.grant, t["id"])
        saved = wb.draft(self.store, self.grant, t["id"], dict(saved, content="draft", cursor=3, anchor=1))
        def stored_draft():
            with self.store.tx() as db:
                return wb._read(db, self.grant, t["id"])

        before = stored_draft()
        self.assertEqual(saved["run"], t["run"])
        self.assertNotIn("run", before)
        self.store = Store(self.store.root)
        req = self.req(t)
        first = self.call(**req)
        self.assertTrue(first["recoveringAnswer"])
        self.assertEqual(first, self.call(**req))
        for change in (dict(operationID=uid()), dict(change="retry"), dict(confirmed=False), dict(files=[])):
            with self.assertRaises(Reject):
                self.call(**dict(req, **change))
        with self.assertRaises(Reject):
            self.call("enqueue", task=t["id"], run=first["run"], text="again", operationID=uid())
        with self.assertRaises(Reject):
            wb.guide(self.store, dict(task=t["id"], projectID=self.grant, operationID=uid(), text="go"))
        with self.assertRaises(Reject):
            wb.api(
                self.store,
                "POST",
                "/api/tasks/" + t["id"] + "/stop",
                dict(operationID=uid(), run=t["run"]),
                native=True,
            )
        self.assertTrue(self.worker.next_task())
        result = self.read(t)
        self.assertEqual(
            (result["answer"], result["prompt"], result["status"]), ("partrest", "initial", "completed")
        )
        # Text-only drafts project the current run without rewriting the stored row.
        self.assertNotEqual(first["run"], t["run"])
        self.assertEqual(result["run"], first["run"])
        self.assertEqual(stored_draft(), before)
        self.assertEqual(wb.draft(self.store, self.grant, t["id"]), dict(saved, run=first["run"]))
        self.assertFalse(result.get("answerRecovery"))
        self.assertEqual(self.call(**req)["run"], first["run"])
        self.assertFalse(self.worker.next_task())

    def stop_row(self, row):
        """Menu command on a different visible conversation, real owner socket handler."""
        window = object.__new__(desktop.Window)
        window.task = uid()
        window.snapshot = {"id": window.task, "run": uid(), "recoveringAnswer": True}
        window.busy = window.closed = False
        window.refresh = lambda: None
        window.async_call = lambda job, done: done(job())
        posts = []

        def call(**request):
            if request["action"] == "ui":
                posts.append(request)
            reply = base["Modes"].native(self, **request)
            if "failure" in reply:
                raise Reject(reply["failure"])
            return reply

        window.call = call
        Library(window, desktop).stop(row)
        return posts

    def test_stop_recovery_from_other_row(self):
        original = self.turn()
        resumed = self.call(**self.req(original))
        row = base["Modes"].native(self, action="desktop")["tasks"][0]
        self.assertEqual(row["run"], resumed["run"])
        posts = self.stop_row(row)
        self.assertEqual(len(posts), 1)
        self.assertEqual(posts[0]["body"]["run"], row["run"])
        self.assertEqual(posts[0]["path"], "/api/tasks/" + row["id"] + "/stop")
        self.worker.next_task()
        self.assertEqual(self.read(resumed)["status"], "cancelled")
        self.assertEqual(self.stop_row(row), [])

    def test_stop_rejects_previous_run(self):
        original = self.turn()
        resumed = self.call(**self.req(original))
        row = base["Modes"].native(self, action="desktop")["tasks"][0]
        for change in (dict(run=original["run"]), dict(thread=uid()), dict(metadata=uid())):
            self.assertEqual(self.stop_row(dict(row, **change)), [])
        with self.assertRaises(Reject):
            self.stop_row(dict(row, projectID=uid()))
        self.assertEqual(self.read(resumed)["status"], "queued")

    def test_normal_stop_payload_unchanged(self):
        t = self.start()
        row = base["Modes"].native(self, action="desktop")["tasks"][0]
        self.assertEqual(set(self.stop_row(row)[0]["body"]), {"operationID"})
        self.worker.next_task()
        self.assertEqual(self.read(t)["status"], "cancelled")

    def test_no_guess(self):
        for prompt in ("legacy", "broken", "used", "empty"):
            t = self.turn(prompt)
            self.assertFalse(t.get("answerRecovery"), prompt)
        self.assertFalse(self.turn(mode="plan").get("answerRecovery"))

    def test_stop_before_dispatch(self):
        t = self.start()
        wb.api(self.store, "POST", "/api/tasks/" + t["id"] + "/stop", dict(operationID=uid()), native=True)
        self.worker.next_task()
        self.assertFalse(self.read(t).get("answerRecovery"))

    def test_no_file(self):
        file = self.call("attach", path="read.txt")
        t = self.call("start", text="file", files=[file], operationID=uid())
        self.worker.next_task()
        (self.root / "read.txt").unlink()
        self.assertFalse(self.read(t).get("answerRecovery"))
        self.assertTrue(self.read(t)["answerManual"])

    def test_changed_source_and_auth(self):
        t = self.turn()
        req = self.req(t)
        for change in (
            dict(output="changed"),
            dict(prompt="other"),
            dict(activities=[{}]),
            dict(webOrigin={}),
            dict(attachments=[{}]),
            dict(backlog=[{}]),
            dict(nextTask=uid()),
        ):
            with self.store.tx() as db:
                row = tasks.load(db, t["id"], "workbench", local=True)
                tasks.save(db, dict(row, **change))
            with self.assertRaises(Reject):
                self.call(**req)
            with self.store.tx() as db:
                tasks.save(db, row)
        req = self.req(self.read(t))
        self.root.rename(self.base / "before")
        self.root.mkdir()
        with self.assertRaises(Reject):
            self.call(**req)

    def test_authority(self):
        t = self.turn()
        req = self.req(t)
        with self.assertRaises(Reject):
            desktop_ops.request(self.store, dict(req, projectID=None))
        with self.assertRaises(Reject):
            wb.api(self.store, "GET", "/api/tasks/" + t["id"], {})
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.call(**req)

    def test_changed_model_at_dispatch(self):
        t = self.turn()
        self.call(**self.req(t))
        with self.store.tx() as db:
            Store.update(db, model="new")
        self.worker.next_task()
        self.assertEqual(self.read(t)["answer"], "part")
        self.assertFalse(self.read(t).get("answerRecovery"))

    def test_no_automatic_replay(self):
        t = self.turn()
        self.call(**self.req(t))
        self.worker.recover()
        self.assertEqual(self.read(t)["status"], "interrupted")
        self.assertFalse(self.worker.next_task())

    def test_recovery_tool_refused(self):
        t = self.turn("tool")
        self.call(**self.req(t))
        self.worker.next_task()
        self.assertEqual(self.read(t)["status"], "failed")
        self.assertFalse(self.read(t).get("pending"))
        self.assertFalse((self.root / "bad").exists())

    def test_stale_after_follow(self):
        t = self.turn()
        self.call("follow", task=t["id"], run=t["run"], text="next", operationID=uid())
        with self.assertRaises(Reject):
            self.call(**self.req(t))


if __name__ == "__main__":
    unittest.main()
