#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner-only queue movement with the real store and worker."""

import runpy
import sys
import unittest
from unittest.mock import patch
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import local_reading
import desktop_ops
import tasks
import workbench
from store import Reject, Store, uid


class Order(unittest.TestCase):
    start = base["Modes"].start
    call = base["Modes"].call
    read = base["Modes"].read
    run_one = base["Modes"].run_one

    def setUp(self):
        base["Modes"].setUp(self)
        t = self.start("chat")
        self.key = dict(task=t["id"], run=t["run"])
        for body in ("first", "second", "third", "fourth"):
            self.t = self.call("enqueue", **self.key, operationID=uid(), text=body)

    def change(self, i, mode="front", row=None):
        row = row or self.t
        return dict(mode=mode, **self.key, item=row["backlog"][i]["id"],
                    revision=row["revision"], operationID=uid())

    def order(self, row):
        return [item["text"] for item in row["backlog"]]

    def test_move_and_deliver(self):
        self.assertTrue(self.t["queueFront"])
        row = self.call(**self.change(2, "up"))
        self.assertEqual(self.order(row), ["first", "third", "second", "fourth"])
        row = self.call(**self.change(1, "down", row))
        req = self.change(3, row=row)
        new = self.call(**req)
        self.assertEqual(self.order(new), ["fourth", "first", "second", "third"])
        self.assertEqual(self.call(**req), new)
        with self.assertRaises(Reject):
            self.call(**dict(req, mode="up"))
        reopened = desktop_ops.request(Store(self.store.root), dict(mode="read", task=self.t["id"], projectID=self.grant))
        self.assertEqual(reopened["backlog"], new["backlog"])
        late = self.change(2, row=new)
        parent = self.run_one(new, "chat")
        with self.assertRaises(Reject):
            self.call(**late)
        self.assertEqual(self.call(**req)["nextTask"], parent["nextTask"])
        for item in new["backlog"]:
            self.assertEqual(parent["nextTask"], item["id"])
            parent = self.run_one(dict(id=item["id"]), "chat")
            self.assertEqual(parent["prompt"], item["text"])
        self.assertFalse(parent["nextTask"])
        self.assertFalse(self.worker.next_task())

    def test_parallel(self):
        def move(req):
            try:
                return self.call(**req)
            except Reject:
                return None

        with ThreadPoolExecutor(2) as pool:
            rows = list(pool.map(move, [self.change(2), self.change(3)]))
        winner, = [row for row in rows if row]
        self.assertEqual(self.read(self.t)["backlog"], winner["backlog"])
        self.assertEqual(winner["revision"], self.t["revision"] + 1)

    def test_invalid_edges(self):
        req = self.change(2)
        for data in [self.change(0), self.change(0, "up"), self.change(3, "down"),
                     dict(req, run=uid()), dict(req, revision=True), dict(req, files=[]),
                     dict(req, item=uid()), dict(req, taskMode="agent")]:
            with self.assertRaises(Reject):
                self.call(**data)
        peer = self.start("chat")
        with self.assertRaises(Reject):
            self.call(**dict(req, task=peer["id"], run=peer["run"], revision=0))
        self.assertEqual(self.read(self.t)["backlog"], self.t["backlog"])

    def test_draft_and_attachment(self):
        content = workbench.draft(self.store, self.grant, self.t["id"])
        content = workbench.draft(self.store, self.grant, self.t["id"],
                                  dict(content, content="draft", cursor=4, anchor=1))
        file = self.call("attach", path="read.txt")
        home = workbench.draft(self.store, self.grant, None)
        home = workbench.draft(self.store, self.grant, None, dict(home, files=[file]))
        self.call(**self.change(3))
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), content)
        self.assertEqual(workbench.draft(self.store, self.grant, None), home)

    def test_revoked(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.call(**self.change(1))

    def pending(self, row, index, action, source="queue", **kw):
        self.assertTrue(row["pendingActions"])
        owner = (row["projectID"], row["id"], row["run"], row["thread"])
        item = row["guidance" if source == "queue" else "backlog"][index]["id"]
        return desktop_ops.pending_action(self.store, owner, row["revision"], source, item, action, **kw)

    def test_pending_full_text_edit_demote(self):
        body = "first\n" + "图文" * 600 + " last"
        edited = self.call(**self.change(1, "edit"), text=body)
        req = self.change(1, "promote", edited)
        row = self.call(**req)
        self.assertEqual(len(row["guidance"][0]["text"]), 256)
        self.assertEqual(self.pending(row, 0, "read"), body)
        for invalid in (" ", "x" * 16385):
            with self.assertRaises(Reject):
                self.pending(row, 0, "edit", value=invalid)
        self.pending(row, 0, "edit", value=body + "!")
        with self.assertRaises(Reject):
            self.pending(row, 0, "remove")
        row = self.call(**req)
        self.assertEqual(len(row["guidance"]), 1)
        self.assertEqual(self.pending(row, 0, "read"), body + "!")
        demoted = self.call("demote", **self.key, item=row["guidance"][0]["id"],
                            revision=row["revision"], operationID=uid())
        self.assertFalse(demoted["guidance"])
        self.assertEqual(self.order(demoted), ["first", "third", "fourth", body + "!"])

    def test_guidance_delete_and_consumed(self):
        row = self.call(**self.change(0, "promote"))
        row = self.call(**self.change(0, "promote", row))
        self.pending(row, 0, "remove")
        row = self.read(row)
        self.assertEqual(self.pending(row, 0, "read"), "second")
        with self.store.tx() as db:
            task = workbench.get_task(self.store, db, row["id"])
            task["queue"] = []
            tasks.save(db, task)
        for action in ("read", "edit", "remove", "recall"):
            with self.assertRaises(Reject):
                self.pending(row, 0, action, value="late")
        self.assertEqual(self.read(row)["revision"], row["revision"])
        self.assertFalse(workbench.draft(self.store, self.grant, row["id"])["content"])

    def test_same_turn_only_and_draft_conflict(self):
        row = self.call(**self.change(0, "promote"))
        task = row["id"]
        other = self.start("chat")
        file = self.call("attach", path="read.txt")
        home = workbench.draft(self.store, self.grant, None)
        home = workbench.draft(self.store, self.grant, None,
                               dict(home, files=[file], content="home", cursor=3, anchor=1))
        saved = workbench.draft(self.store, self.grant, task)
        saved = workbench.draft(self.store, self.grant, task, dict(saved, content=" ", mode="guide"))
        with self.assertRaises(Reject):
            self.pending(row, 0, "recall", draft_revision=saved["revision"])
        blank = workbench.draft(self.store, self.grant, task, dict(saved, content=""))
        with self.assertRaises(Reject):
            self.pending(row, 0, "recall", draft_revision=saved["revision"])
        for mismatch in (dict(id=other["id"]), dict(thread=other["thread"]), dict(projectID=None),
                         dict(run=uid()), dict(revision=True)):
            with self.assertRaises(Reject):
                self.pending(dict(row, **mismatch), 0, "recall", draft_revision=blank["revision"])
        new = self.pending(row, 0, "recall", draft_revision=blank["revision"])
        self.assertEqual(new["content"], "first")
        self.assertEqual((new["cursor"], new["anchor"], new["mode"], new["taskMode"]), (5, 5, "guide", "chat"))
        self.assertNotEqual(new["operationID"], blank["operationID"])
        reopened = Store(self.store.root)
        self.assertEqual(workbench.draft(reopened, self.grant, task), new)
        self.assertFalse(workbench.draft(reopened, self.grant, other["id"])["content"])
        self.assertEqual(workbench.draft(reopened, self.grant, None), home)
        self.assertEqual(self.read(row)["guidance"], [])
        with self.assertRaises(Reject):
            self.pending(row, 0, "recall", draft_revision=blank["revision"])

    def test_recall_rollback_and_contention(self):
        from unittest.mock import patch
        row = self.t
        with patch.object(desktop_ops, "save", side_effect=OSError()):
            with self.assertRaises(OSError):
                self.pending(row, 1, "recall", "backlog")
        self.assertEqual(self.read(row)["backlog"], row["backlog"])
        self.assertFalse(workbench.draft(self.store, self.grant, row["id"])["content"])

        def attempt(i):
            try:
                return self.pending(row, i, "recall", "backlog")
            except Reject:
                return None

        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(attempt, (1, 2)))
        winner, = [d for d in results if d]
        self.assertEqual(workbench.draft(self.store, self.grant, row["id"]), winner)
        remaining = self.read(row)
        self.assertEqual(self.order(remaining), [s for s in self.order(row) if s != winner["content"]])
        self.assertFalse(remaining["nextTask"])

    def test_unsent_draft_and_late_edit_follow_automatic_queue(self):
        old = self.t["id"]
        content = workbench.draft(self.store, self.grant, old)
        saved = workbench.draft(self.store, self.grant, old,
                                dict(content, content="未发稿", cursor=1, anchor=3, mode="guide"))
        for row in (self.t, *self.t["backlog"][:2]):
            self.run_one(row, "chat")
        head = self.t["backlog"][2]["id"]
        latest = workbench.draft(Store(self.store.root), self.grant, head)
        for key in ("operationID", "revision", "anchor", "cursor", "mode", "taskMode", "content"):
            self.assertEqual(latest[key], saved[key])
        updated = dict(saved, content="新文字", operationID=uid(), cursor=3, anchor=1)
        workbench.draft(self.store, self.grant, old, updated, snapshot=self.t)
        actual = workbench.draft(self.store, self.grant, head)
        self.assertEqual((actual["content"], actual["cursor"], actual["anchor"]), ("新文字", 3, 1))
        self.assertFalse(workbench.draft(self.store, self.grant, old)["content"])
        with self.assertRaises(Reject):
            workbench.draft(self.store, self.grant, old, saved, snapshot=self.t)
        self.assertEqual(workbench.draft(self.store, self.grant, head), actual)

    def test_first_autosave_after_queue_and_peer_conflict(self):
        old = self.t["id"]
        blank = workbench.draft(self.store, self.grant, old)
        self.run_one(self.t, "chat")
        self.run_one(self.t["backlog"][0], "chat")
        head = self.t["backlog"][1]["id"]
        change = dict(blank, content="late", cursor=4)
        workbench.draft(self.store, self.grant, old, change, snapshot=self.t)
        winner = workbench.draft(Store(self.store.root), self.grant, head)
        self.assertEqual(winner["content"], "late")
        with self.assertRaises(Reject):
            workbench.draft(self.store, self.grant, old, dict(blank, content="other"), snapshot=self.t)
        self.assertEqual(workbench.draft(self.store, self.grant, head), winner)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            workbench.draft(self.store, self.grant, old, change, snapshot=self.t)
        with self.store.tx() as db:
            self.assertIsNone(workbench._read(db, self.grant, head))

    def test_leave_occupied_destination_and_file_draft_in_place(self):
        old = self.t["id"]
        child, grandchild = [item["id"] for item in self.t["backlog"][:2]]
        blank = workbench.draft(self.store, self.grant, old)
        saved = workbench.draft(self.store, self.grant, old, dict(blank, content="original"))
        file = self.call("attach", path="read.txt")
        with self.store.tx() as db:
            workbench._put(db, self.grant, child, dict(content="other", cursor=3, anchor=0,
                           operationID=uid(), files=[file], run=uid(), taskMode="chat"))
            protected = workbench._read(db, self.grant, child)
        self.run_one(self.t, "chat")
        self.run_one(dict(id=child), "chat")
        self.assertEqual(workbench.draft(self.store, self.grant, old), saved)
        with self.store.tx() as db:
            self.assertEqual(workbench._read(db, self.grant, child), protected)
            self.assertIsNone(workbench._read(db, self.grant, grandchild))

    def test_queue_recall_preserves_delivery(self):
        self.pending(self.t, 1, "edit", "backlog", value="second!")
        row = self.read(self.t)
        self.pending(row, 2, "recall", "backlog")
        parent = self.run_one(row, "chat")
        for body in ("first", "second!", "fourth"):
            parent = self.run_one(dict(id=parent["nextTask"]), "chat")
            self.assertEqual(parent["prompt"], body)
        self.assertFalse(parent["nextTask"])
        self.assertFalse(self.worker.next_task())
        self.assertFalse(workbench.draft(self.store, self.grant, row["id"])["content"])
        self.assertEqual(workbench.draft(self.store, self.grant, parent["id"])["content"], "third")
        with self.assertRaises(Reject):
            self.pending(row, 0, "read", "backlog")

    def test_personal_guidance_and_grant_loss(self):
        req = dict(mode="start", projectID=None, ordinary=True, files=[], text="home", operationID=uid())
        p = desktop_ops.request(self.store, req)
        workbench.guide(self.store, dict(task=p["id"], projectID=None, text="help", operationID=uid()))
        p = desktop_ops.request(self.store, dict(mode="read", task=p["id"], projectID=None))
        self.assertEqual(self.pending(p, 0, "recall")["content"], "help")
        self.assertEqual(workbench.draft(self.store, None, p["id"])["content"], "help")
        row = self.call(**self.change(1, "promote"))
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        for op in ("read", "edit", "recall", "remove"):
            with self.assertRaises(Reject):
                self.pending(row, 0, op, value="late")

    def interrupt(self):
        with self.store.tx() as db:
            row = tasks.load(db, self.t["id"], "workbench", local=True)
            row["phase"] = "running"
            tasks.save(db, row)
        self.worker.recover()
        self.store = Store(self.store.root)
        result = self.read(self.t)
        self.assertEqual(result["status"], "interrupted")
        self.assertNotIn("pendingActions", result)
        return result

    @staticmethod
    def owner(row):
        return row["projectID"], row["id"], row["run"], row["thread"]

    def test_restore_edit_after_removal(self):
        row = self.t
        args = self.store, self.owner(row), row["backlog"][0]["id"]
        saved = workbench.draft(self.store, self.grant, row["id"])
        saved = workbench.draft(self.store, self.grant, row["id"],
                                dict(saved, content="Unsent", cursor=4, anchor=1, mode="guide"))
        with self.assertRaises(Reject):
            local_reading.restore_pending_edit(*args, saved, "draft")
        self.pending(row, 0, "remove", "backlog")
        remaining = self.read(row)
        with self.assertRaises(Reject):
            self.pending(row, 0, "edit", "backlog", value="draft")
        for value in (" ", "x" * 16377):
            with self.assertRaises(Reject):
                local_reading.restore_pending_edit(*args, saved, value)
        self.assertEqual(workbench.draft(self.store, self.grant, row["id"]), saved)
        value = "  我\n🌊 "
        new = local_reading.restore_pending_edit(*args, saved, value)
        self.assertEqual(new["content"], "Unsent\n\n" + value)
        self.assertEqual((new["cursor"], new["anchor"], new["mode"]), (4, 1, "guide"))
        with self.assertRaises(Reject):
            local_reading.restore_pending_edit(*args, saved, value)
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, row["id"]), new)
        self.assertEqual(self.read(row), remaining)

    def test_restore_edit_after_worker_consumes_guidance(self):
        row = self.call(**self.change(0, "promote"))
        while row["backlog"]:
            row = self.call(**self.change(0, "remove", row))
        self.engine.write_text("""#!/usr/bin/env python3
import json, signal
signal.alarm(4)
start = json.loads(input())
assert start['op'] == 'start'
message = json.loads(input())
assert message['op'] == 'steer' and message['text'] == 'first'
print(json.dumps(dict(v=1, id=start['id'], event='done')), flush=True)
""")
        self.assertTrue(self.worker.next_task())
        final = self.read(row)
        self.assertEqual(final["status"], "completed")
        self.assertEqual(final["revision"], row["revision"])
        self.assertFalse(final["guidance"])
        with self.assertRaises(Reject):
            self.pending(row, 0, "edit", value="new")
        file = self.call("attach", path="read.txt")
        saved = workbench.draft(self.store, self.grant, row["id"])
        saved = workbench.draft(self.store, self.grant, row["id"],
                                dict(saved, files=[file], content="Note", cursor=1, anchor=4))
        args = self.store, self.owner(row), row["guidance"][0]["id"], saved, "new"
        with patch.object(desktop_ops, "read_attachment", side_effect=AssertionError):
            new = local_reading.restore_pending_edit(*args)
        self.assertEqual((new["content"], new["cursor"], new["anchor"]), ("Note\n\nnew", 1, 4))
        self.assertEqual(new["files"], [file])
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, row["id"]), new)
        self.assertFalse(self.worker.next_task())
        self.assertEqual(self.read(row), final)

    def test_restore_personal_edit_without_moving_the_caret(self):
        row = desktop_ops.request(self.store, dict(mode="start", projectID=None, ordinary=True,
                                                   files=[], text="home", operationID=uid()))
        workbench.guide(self.store, dict(task=row["id"], projectID=None, text="help", operationID=uid()))
        row = desktop_ops.request(self.store, dict(mode="read", task=row["id"], projectID=None))
        saved = workbench.draft(self.store, None, row["id"])
        saved = workbench.draft(self.store, None, row["id"], dict(saved, content="draft", cursor=2, anchor=2))
        self.pending(row, 0, "remove")
        recovered = local_reading.restore_pending_edit(
            self.store, self.owner(row), row["guidance"][0]["id"], saved, "edit"
        )
        self.assertEqual((recovered["content"], recovered["cursor"], recovered["anchor"]), ("draft\n\nedit", 2, 2))
        self.assertEqual(recovered["files"], [])
        self.assertFalse(workbench.draft(self.store, None, None)["content"])

    def test_restore_edit_rechecks_authority_and_owner(self):
        row = self.t
        saved = workbench.draft(self.store, self.grant, row["id"])
        self.pending(row, 0, "remove", "backlog")
        owner = self.owner(row)
        item = row["backlog"][0]["id"]
        for i in range(len(owner)):
            other = owner[:i] + (uid(),) + owner[i+1:]
            with self.assertRaises(Reject):
                local_reading.restore_pending_edit(self.store, other, item, saved, "draft")
        self.assertFalse(workbench.draft(self.store, self.grant, row["id"])["content"])
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            local_reading.restore_pending_edit(self.store, owner, item, saved, "draft")

    def test_copy_unconsumed_after_restart(self):
        guidance = "  " + "文字" * 250 + "\nLast line 🌊  "
        edited = self.call(**self.change(0, "edit"), text=guidance)
        active = self.call(**self.change(0, "promote", edited))
        with self.assertRaises(Reject):
            self.pending(active, 0, "copy")
        saved = workbench.draft(self.store, self.grant, active["id"])
        saved = workbench.draft(self.store, self.grant, active["id"],
                                dict(saved, content="Unsent", cursor=1, anchor=4))
        row = self.interrupt()
        self.assertEqual(row["guidance"][0]["text"], guidance[:256])
        for source, item, expected in (("queue", row["guidance"][0], guidance),
                                       ("backlog", row["backlog"][0], "second")):
            args = self.store, self.owner(row), row["revision"], source, item["id"]
            self.assertEqual(desktop_ops.pending_action(*args, "copy"), expected)
            for action in ("edit", "recall", "read", "remove"):
                with self.assertRaises(Reject):
                    desktop_ops.pending_action(*args, action, value="late")
        self.assertEqual(self.read(row), row)
        self.assertEqual(workbench.draft(self.store, self.grant, row["id"]), saved)
        self.assertFalse(self.worker.next_task())

    def test_interrupted_copy_rechecks_identity(self):
        row = self.interrupt()
        owner = self.owner(row)
        revision, item = row["revision"], row["backlog"][0]["id"]
        def copy(key=owner, order=revision, source="backlog", message=item):
            return desktop_ops.pending_action(self.store, key, order, source, message, "copy")

        for i in range(4):
            with self.assertRaises(Reject):
                copy(owner[:i] + (uid(),) + owner[i+1:])
        for args in (dict(order=revision+1), dict(source="queue"), dict(message=uid())):
            with self.assertRaises(Reject):
                copy(**args)
        with self.assertRaises(Reject):
            self.call(**self.change(0, "copy", row))
        self.call(**self.change(0, "remove", row))
        with self.assertRaises(Reject):
            copy()
        with self.assertRaises(Reject):
            copy(order=revision+1)
        self.assertEqual(self.order(self.read(row)), ["second", "third", "fourth"])

    def test_interrupted_copy_rechecks_access(self):
        row = self.interrupt()
        args = self.store, self.owner(row), row["revision"], "backlog", row["backlog"][0]["id"], "copy"
        with self.store.tx() as db:
            original = tasks.load(db, row["id"], "workbench", local=True)
        for extra in (dict(phase="completed"), dict(phase="cancelled"), dict(phase="failed"),
                      dict(stop=uid()), dict(webOrigin=uid()), dict(nextTask=uid()), dict(goalLocal=True)):
            with self.store.tx() as db:
                tasks.save(db, dict(original, **extra))
            with self.assertRaises(Reject):
                desktop_ops.pending_action(*args)
        with self.store.tx() as db:
            tasks.save(db, original)
            db.execute("INSERT INTO desktop_threads(grantID,thread,archived) VALUES (?,?,1)",
                       (self.grant, row["thread"]))
        with self.assertRaises(Reject):
            desktop_ops.pending_action(*args)
        with self.store.tx() as db:
            db.execute("DELETE FROM desktop_threads")
        self.assertEqual(desktop_ops.pending_action(*args), "first")
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            desktop_ops.pending_action(*args)

    def test_excluded(self):
        for extra in [dict(stop=uid()), dict(phase="cancelled"), dict(phase="interrupted"),
                      dict(webOrigin=uid()), dict(phase="completed"), dict(goal={"state": "review"})]:
            with self.store.tx() as db:
                row = tasks.load(db, self.t["id"], "workbench", local=True)
                tasks.save(db, dict(row, **extra))
            with self.assertRaises(Reject):
                self.pending(self.t, 1, "recall", "backlog")
            with self.assertRaises(Reject):
                self.call(**self.change(2))
            with self.store.tx() as db:
                self.assertEqual(tasks.load(db, self.t["id"], "workbench", local=True)["backlog"], self.t["backlog"])
                tasks.save(db, row)


if __name__ == "__main__":
    unittest.main()
