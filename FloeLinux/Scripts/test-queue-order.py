#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner-only queue movement with the real store and worker."""

import runpy
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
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

    def test_excluded(self):
        for extra in [dict(stop=uid()), dict(phase="cancelled"), dict(phase="interrupted"),
                      dict(webOrigin=uid()), dict(phase="completed"), dict(goal={"state": "review"})]:
            with self.store.tx() as db:
                row = tasks.load(db, self.t["id"], "workbench", local=True)
                tasks.save(db, dict(row, **extra))
            with self.assertRaises(Reject):
                self.call(**self.change(2))
            with self.store.tx() as db:
                self.assertEqual(tasks.load(db, self.t["id"], "workbench", local=True)["backlog"], self.t["backlog"])
                tasks.save(db, row)


if __name__ == "__main__":
    unittest.main()
