#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exact schedule history through the real local scheduler, a manual clock and synthetic worker."""

import runpy
import sys
import unittest
from pathlib import Path

base = runpy.run_path(str(Path(__file__).with_name("test-task-schedule.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import schedule_runs as runs
import task_schedule as sched
import tasks
import workbench
from store import Reject, uid, encode


class Runs(unittest.TestCase):
    fixture = base["Schedule"]
    for name in ("setUp", "native", "call", "start", "read", "run_one", "bind", "count",
                 "command", "post", "status", "tick"):
        locals()[name] = getattr(fixture, name)

    def scope(self):
        k = self.key
        return (self.store.root, (k["projectID"], k["task"], k["run"], k["thread"], 1),
                self.status()["revision"])

    def fire(self, n=1):
        self.post(self.command(hours=1))
        for index in range(n):
            if index:
                self.now += 3599
                self.clock = sched.Clock(lambda: self.now)
            self.tick(1 if index else 5)
            self.assertTrue(self.worker.next_task())
        source = self.scope()
        return source, runs.recent(*source)[0]

    def change(self, cid, **data):
        with self.store.tx() as db:
            t = workbench.get_task(self.store, db, cid)
            tasks.save(db, dict(t, **data))

    def test_repeated_same_prompt_exact_result_and_manual_follow(self):
        draft = workbench.draft(self.store, self.grant, self.t["id"])
        draft = workbench.draft(self.store, self.grant, self.t["id"],
                                dict(draft, content="keep", anchor=1, cursor=3))
        source, (new, old) = self.fire(2)
        self.assertEqual(new.due - old.due, 3600)
        self.change(old.task, output="first")
        self.change(new.task, output="second")
        with self.assertRaises(Reject):
            runs.recent(*source, old)
        manual = self.call("follow", task=new.task, run=new.run, text="next", operationID=uid())
        self.worker.next_task()
        self.bind(manual)
        source = self.scope()
        new, old = runs.recent(*source)[0]
        for item, answer in ((old, "first"), (new, "second"), (old, "first")):
            self.assertEqual(runs.recent(*source, item)[1], answer)
            self.assertTrue(runs.unchanged(*source, item))
        self.assertEqual(self.count(), 4)
        self.assertFalse(self.worker.next_task())
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), draft)

    def test_recent_bound_and_reopen(self):
        source, rows = self.fire(13)
        self.assertEqual(len(rows), 12)
        self.assertEqual(len(set(r.task for r in rows)), 12)
        self.assertEqual(rows[0].due, self.now)
        self.assertEqual(runs.recent(*source, rows[-1])[1], "agent reply")
        self.assertTrue(runs.unchanged(*source, rows[-1]))
        self.assertEqual(self.count(), 14)

    def test_skipped_unfinished_and_cancelled(self):
        self.post(self.command(hours=1))
        self.tick(5)
        self.now += 3599
        self.clock = sched.Clock(lambda: self.now)
        self.tick(1)
        source = self.scope()
        (item,) = runs.recent(*source)[0]
        self.assertEqual(item.phase, "queued")
        self.assertEqual(item.due, self.now - 3600)
        with self.assertRaises(Reject):
            runs.recent(*source, item)
        self.worker.recover()
        (interrupted,) = runs.recent(*source)[0]
        self.assertEqual(interrupted.phase, "interrupted")
        self.post(self.command("cancel"))
        self.assertFalse(runs.unchanged(*source, interrupted))
        self.assertEqual(runs.recent(*self.scope())[0], [interrupted])
        self.assertEqual(self.count(), 2)

    def test_personal_chat_and_replaced_schedule(self):
        t = self.native(action="compose", mode="start", projectID=None, ordinary=True, taskMode="chat",
                        operationID=uid(), files=[], text="example")
        self.worker.next_task()
        self.bind(t)
        source, (item,) = self.fire()
        self.assertEqual(runs.recent(*source, item)[1], "chat reply")
        self.bind(self.native(action="compose", mode="read", task=item.task, projectID=None))
        self.post(self.command("cancel"))
        newer, (other,) = self.fire()
        self.assertNotEqual(item.task, other.task)
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*newer, item)

    def test_damaged_receipt_no_fallback(self):
        source, (new, old) = self.fire(2)
        with self.store.tx() as db:
            db.execute("UPDATE local_ops SET receipt=? WHERE origin LIKE ?",
                       (encode(dict(task=new.task)), "schedule:%:" + str(old.due)))
        self.assertFalse(runs.unchanged(*source, old))
        with self.assertRaises(Reject):
            runs.recent(*source, old)

    def test_replaced_run(self):
        source, (_, old) = self.fire(2)
        self.change(old.task, run=uid())
        with self.assertRaises(Reject):
            runs.recent(*source)
        self.assertFalse(runs.unchanged(*source, old))

    def test_deleted_record(self):
        source, (_, old) = self.fire(2)
        with self.store.tx() as db:
            db.execute("DELETE FROM tasks WHERE id=?", (old.task,))
        self.assertFalse(runs.unchanged(*source, old))
        with self.assertRaises(Reject):
            runs.recent(*source, old)

    def test_archived(self):
        source, (item,) = self.fire()
        with self.store.tx() as db:
            db.execute("INSERT OR REPLACE INTO desktop_threads VALUES(?,?,NULL,0,1,?)",
                       (self.grant, self.t["id"], uid()))
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source)

    def test_same_name_different_grant_and_revocation(self):
        source, (item,) = self.fire()
        with self.store.tx() as db:
            other = self.store.grant(db, "workbench", uid(), "Lab", self.root / "other", True, False,
                                     workbench=True)
        with self.assertRaises(Reject):
            runs.recent(source[0], (other, *source[1][1:]), source[2], item)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source)

    def test_replaced_root(self):
        source, (item,) = self.fire()
        self.root.rename(self.base / "before")
        self.root.mkdir()
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source, item)

    def test_no_error_page_or_internal_text(self):
        source, (item,) = self.fire()
        self.change(item.task, output="<html>bad gateway</html>", phase="failed", reason="internal")
        (item,) = runs.recent(*source)[0]
        self.assertEqual(item.phase, "failed")
        self.assertEqual(runs.recent(*source, item)[1], "")


if __name__ == "__main__":
    unittest.main()
