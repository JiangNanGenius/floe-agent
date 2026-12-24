#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local schedules. Temporary stores and a manual clock only."""

import unittest
import runpy
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
import task_schedule as sched
import library
import tasks
import workbench
from store import Reject, uid, Store


class Schedule(unittest.TestCase):
    native = base["Modes"].native
    call = base["Modes"].call
    start = base["Modes"].start
    read = base["Modes"].read
    run_one = base["Modes"].run_one

    def setUp(self):
        base["Modes"].setUp(self)
        self.now = 2000000000
        self.clock = sched.Clock(lambda: self.now)
        self.t = self.run_one(self.start(), "agent")
        self.bind(self.t)

    def bind(self, t):
        self.key = dict(
            action="task-schedule", task=t["id"], projectID=t["projectID"], run=t["run"], thread=t["thread"]
        )

    def post(self, req):
        return sched.request(self.store, req, lambda: self.now)

    def status(self):
        return self.post(dict(self.key, mode="list"))

    def command(self, mode="create", **opts):
        row = self.status()
        fields = dict(self.key, mode=mode, revision=row["revision"], operationID=uid(), confirmed=True)
        if mode == "create":
            fields.update(hours=0, due=self.now + 5, text="next", binding=row["binding"])
        fields.update(opts)
        return fields

    def tick(self, after, clock=None):
        self.now += after
        with self.store.tx() as db:
            (clock or self.clock).tick(self.store, db)

    def count(self):
        with self.store.tx() as db:
            return db.execute("SELECT COUNT(*) FROM tasks").fetchone()[0]

    def test_at_most_one_and_draft(self):
        draft = workbench.draft(self.store, self.grant, self.t["id"])
        draft = workbench.draft(
            self.store, self.grant, self.t["id"], dict(draft, content="keep", anchor=0, cursor=3)
        )
        req = self.command()
        self.assertEqual(self.post(req), self.post(req))
        self.tick(4)
        self.assertEqual(self.count(), 1)
        self.tick(1)
        self.assertEqual(self.post(req)["plan"]["outcome"], "queued")
        self.assertEqual(self.count(), 2)
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.status()["plan"]["outcome"], "completed")
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), draft)
        child = self.read(dict(id=self.read(self.t)["nextTask"]))
        self.assertEqual(
            (child["thread"], child["previousTask"], child["prompt"]), (self.t["id"], self.t["id"], "next")
        )
        self.tick(8)
        self.assertEqual(self.count(), 2)
        self.assertFalse(self.worker.next_task())

    def test_repeat_concurrency(self):
        req = self.command(hours=1)
        self.post(req)

        def fire(clock):
            with self.store.tx() as db:
                clock.tick(self.store, db)

        clocks = [sched.Clock(lambda: self.now) for _ in range(3)]
        self.now += 5
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(fire, clocks))
        self.assertEqual(self.count(), 2)
        self.assertTrue(self.worker.next_task())
        self.now += 3597
        self.clock = sched.Clock(lambda: self.now)
        self.tick(3)
        self.assertEqual(self.count(), 3)
        self.assertEqual(self.status()["plan"]["due"], self.now + 3600)
        self.assertTrue(self.worker.next_task())

    def test_skip_on_restart_or_sleep(self):
        self.post(self.command(hours=2))
        self.now += 36000
        self.clock = sched.Clock(lambda: self.now)
        self.tick(1)
        self.assertEqual(self.status()["plan"]["due"], self.now + 4)
        self.tick(20)
        self.assertEqual(self.status()["plan"]["due"], self.now + 7184)
        self.assertEqual(self.count(), 1)

    def test_recover_no_replay(self):
        self.post(self.command())
        self.tick(5)
        self.worker.recover()
        self.tick(1, sched.Clock(lambda: self.now))
        self.assertFalse(self.worker.next_task())
        self.assertEqual(self.status()["plan"]["outcome"], "interrupted")
        self.assertEqual(self.count(), 2)

    def test_control_and_replay(self):
        create = self.command(hours=1)
        self.post(create)
        pause = self.command("pause")
        self.post(pause)
        self.tick(6)
        self.assertEqual(self.post(create)["plan"]["state"], "paused")
        resume = self.command("resume")
        self.assertEqual(self.post(resume)["plan"]["due"], self.now + 3599)
        with self.assertRaises(Reject):
            self.post(dict(pause, operationID=uid()))
        with self.assertRaises(Reject):
            self.post(dict(create, text="changed"))
        self.post(self.command("cancel"))
        self.assertEqual(self.post(resume)["plan"]["state"], "cancelled")
        self.tick(3600)
        self.assertEqual(self.count(), 1)

    def test_atomic_rollback(self):
        self.post(self.command())
        with patch.object(sched, "save", side_effect=Reject("fault")):
            self.tick(5)
        self.assertEqual(self.count(), 1)
        self.assertEqual(self.status()["plan"]["state"], "review")
        self.assertFalse(self.read(self.t)["nextTask"])

    def test_damaged_record_does_not_block_other_threads(self):
        self.post(self.command())
        with self.store.tx() as db:
            db.execute("UPDATE task_schedules SET body='damaged'")
        self.bind(self.run_one(self.start(), "agent"))
        self.post(self.command())
        self.tick(5)
        self.assertEqual(self.count(), 3)
        self.assertEqual(self.status()["plan"]["outcome"], "queued")
        with self.store.tx() as db:
            self.assertEqual(db.execute(
                "SELECT COUNT(*) FROM task_schedules WHERE state='review'"
            ).fetchone()[0], 1)

    def test_busy_repeat_skips_instead_of_enqueuing_twice(self):
        self.post(self.command(hours=1))
        self.tick(5)
        self.now += 3599
        self.clock = sched.Clock(lambda: self.now)
        self.tick(1)
        plan = self.status()["plan"]
        self.assertEqual((plan["skipped"], plan["due"]), (self.now, self.now + 3600))
        self.assertEqual(self.count(), 2)

    def test_invalid_source(self):
        for change in (
            dict(confirmed=False),
            dict(due=self.now),
            dict(hours=True),
            dict(hours=169),
            dict(binding="old"),
            dict(run=uid()),
            dict(projectID=None),
            dict(files=[]),
            dict(text="  "),
        ):
            with self.assertRaises(Reject):
                self.post(self.command(**change))
        for key in ("webOrigin", "sourcePlan", "goalLocal"):
            with self.store.tx() as db:
                row = workbench.get_task(self.store, db, self.t["id"])
                row[key] = uid()
                tasks.save(db, row)
            with self.assertRaises(Reject):
                self.status()
            with self.store.tx() as db:
                row = tasks.load(db, self.t["id"], "workbench", local=True)
                row.pop(key)
                tasks.save(db, row)

    def test_changed_model(self):
        self.post(self.command())
        with self.store.tx() as db:
            Store.update(db, model="different")
        self.tick(5)
        self.assertEqual(self.status()["plan"]["reason"], "model")
        self.assertEqual(self.count(), 1)

    def test_revoke(self):
        self.post(self.command())
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
            self.assertIsNone(sched.read(db, self.t["id"]))
        self.tick(10)
        self.assertEqual(self.count(), 1)
        with self.assertRaises(Reject):
            self.status()

    def test_root_replaced(self):
        self.post(self.command())
        self.root.rename(self.base / "before")
        self.root.mkdir()
        self.tick(5)
        self.assertEqual(self.count(), 1)
        with self.assertRaises(Reject):
            self.status()

    def test_expired_once(self):
        self.post(self.command())
        self.tick(60)
        self.assertEqual(self.status()["plan"]["state"], "missed")
        self.assertEqual(self.count(), 1)

    def test_manual_follow_blocks_old_schedule(self):
        self.post(self.command())
        self.call("follow", task=self.t["id"], run=self.t["run"], text="human", operationID=uid())
        self.worker.next_task()
        self.tick(5)
        self.assertEqual(self.status()["plan"]["state"], "review")
        self.assertEqual(self.count(), 2)

    def test_archive_move_delete(self):
        self.post(self.command())
        with self.store.tx() as db:
            with self.assertRaises(Reject):
                sched.change_owner(db, self.t["id"], "move")
            t = workbench.get_task(self.store, db, self.t["id"])
            library.organize(db, t, dict(self.key, change="archive", metadata=self.t["metadata"]))
            self.assertEqual(sched.read(db, self.t["id"])["state"], "paused")
            library.erase(db, t, self.t["id"])
            self.assertIsNone(sched.read(db, self.t["id"]))
        self.tick(5)
        self.assertEqual(self.count(), 0)

    def test_personal_chat(self):
        first = self.native(
            action="compose",
            mode="start",
            projectID=None,
            ordinary=True,
            taskMode="chat",
            operationID=uid(),
            files=[],
            text="first",
        )
        self.worker.next_task()
        self.bind(first)
        self.assertTrue(self.native(action="desktop")["taskSchedules"])
        self.assertNotIn("taskSchedules", workbench.api(self.store, "GET", "/api/state", {}))
        self.post(self.command())
        self.tick(5)
        self.worker.next_task()
        head = self.native(action="compose", mode="read", task=first["id"])
        child = self.native(action="compose", mode="read", task=head["nextTask"])
        self.assertEqual((child["taskMode"], child["projectID"], child["answer"]), ("chat", None, "chat reply"))


if __name__ == "__main__":
    unittest.main()
