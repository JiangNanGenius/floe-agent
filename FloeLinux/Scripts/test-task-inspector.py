#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native read-only progress with an actual isolated store and synthetic GTK callbacks."""

from pathlib import Path
import runpy
import unittest
from types import SimpleNamespace as NS
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-earlier.py")))
import desktop
import task_inspector as panel
import tasks
from store import Reject, uid


class Progress(unittest.TestCase):
    native = base["Earlier"].native
    prepare = base["Earlier"].prepare
    row = base["Earlier"].row
    mutate = base["Earlier"].mutate
    context = base["Earlier"].context

    def setUp(self):
        base["Earlier"].setUp(self)
        self.owner = (None, self.key, self.info["run"], self.info["thread"], 7)

    def move_to_project(self):
        base["Earlier"].to_project(self)
        self.owner = (self.grant, *self.owner[1:])

    def read(self, page=0):
        return panel.progress(self.root, self.owner, page, lambda: True)

    def test_history_readonly(self):
        before = self.context()
        data = self.store.path.read_bytes()
        for page, count in enumerate([8, 8, 8, 3]):
            rows, more = self.read(page)
            self.assertEqual(more, page < 3)
            self.assertEqual(len(rows), count)
            self.assertTrue(all(r[0] == "completed" and r[1] and r[2] and not r[3] for r in rows))
            self.assertNotIn("回答", str(rows))
        self.assertEqual(data, self.store.path.read_bytes())
        self.assertEqual(before, self.context())
        for invalid in (True, -1, 4, 512):
            with self.assertRaises(Reject):
                self.read(invalid)

    def test_summary_never_passes_free_text(self):
        poison = "sentinel-secret"
        self.mutate(
            self.key,
            output=poison,
            prompt=poison,
            plan=poison,
            activities=[
                dict(id=poison, toolName="files.read", arguments=poison, state="completed"),
                dict(toolName="files.read", path=poison, state="completed"),
                dict(toolName="files.edit", text=poison, state="failed"),
                dict(toolName=poison, state="failed"),
                dict(toolName="exec.shell", state=poison),
            ],
        )
        rows, _ = self.read()
        self.assertEqual(
            rows[0][-1],
            ((("files.read", "completed"), 2), (("files.edit", "failed"), 1), (("other", "failed"), 1)),
        )
        for value in (poison, self.key, self.info["run"], "回答", "第26轮"):
            self.assertNotIn(value, str(rows))
        self.assertEqual(
            panel.summary(dict(phase="blocked", started=None, updated=float("inf"))), ("blocked", "", "", ())
        )

    def test_waiting_and_stop(self):
        for card, state in [("pendingApproval", "approval"), ("pendingQuestion", "question")]:
            self.mutate(self.key, phase="waiting", card={card: {"text": "never-echo"}})
            data = self.store.path.read_bytes()
            rows, _ = self.read()
            self.assertEqual(rows[0][0], state)
            self.assertNotIn("never-echo", str(rows))
            self.assertEqual(data, self.store.path.read_bytes())
        for phase in ["queued", "running", "failed", "blocked", "interrupted", "cancelled", "cancelling"]:
            self.mutate(self.key, phase=phase)
            self.assertEqual(self.read()[0][0][0], phase)
        with self.assertRaises(Reject):
            panel.summary(dict(phase="unexpected"))

    def test_goal_states(self):
        item = dict(
            goalLocal=True,
            localOnly=True,
            workbench=True,
            peer="workbench",
            grantPeer="workbench",
            taskMode="agent",
            phase="cancelled",
            goal={"intent": "pause"},
        )
        self.assertEqual(panel.summary(item)[0], "paused")
        item.update(phase="running", goal={"checking": True})
        self.assertEqual(panel.summary(item)[0], "checking")
        item.update(phase="cancelling", goal={"intent": "pause"})
        self.assertEqual(panel.summary(item)[0], "pausing")

    def test_same_name_revoke_and_root_replacement(self):
        self.move_to_project()
        self.assertTrue(self.read()[0])
        for project in [self.second, None]:
            with self.assertRaises(Reject):
                panel.progress(self.root, (project, *self.owner[1:]), 0, lambda: True)
        folder = self.base / "project"
        folder.rename(self.base / "old")
        folder.mkdir()
        self.assertFalse(panel.valid(self.root, self.owner))
        with self.assertRaises(Reject):
            self.read()

    def test_wrong_run_thread_or_link(self):
        for index in (1, 2, 3):
            ref = list(self.owner)
            ref[index] = uid()
            with self.assertRaises(Reject):
                panel.progress(self.root, tuple(ref), 0, lambda: True)
        self.mutate(self.recent[-1], nextTask=uid())
        with self.assertRaises(Reject):
            self.read()

    def test_non_workbench_and_expired_web(self):
        self.mutate(self.key, webOrigin=dict(task=self.key, revision=uid()))
        with self.assertRaises(Reject):
            self.read()
        self.mutate(self.key, grantPeer="local", workbench=False)
        with self.assertRaises(Reject):
            self.read()

    def test_invalid_menu(self):
        w = self.window()
        self.assertEqual(panel.owner(w), self.owner)
        for field, bad in [
            ("page", "files"),
            ("project", self.grant),
            ("task", uid()),
            ("temp", True),
            ("closed", True),
            ("snapshot", dict(self.info, archived=True)),
            ("state", dict(ordinaryTasks=False)),
        ]:
            with self.subTest(field=field):
                previous = getattr(w, field)
                setattr(w, field, bad)
                self.assertIsNone(panel.owner(w))
                setattr(w, field, previous)

    def window(self):
        return NS(
            root=self.root,
            page="task",
            closed=False,
            temp=None,
            task=self.key,
            state=self.native(action="desktop"),
            snapshot=dict(self.info, projectID=self.owner[0]),
            scope_available=desktop.Window.scope_available,
            project=self.owner[0],
            generation=7,
            async_call=Mock(),
            close_inspector=Mock(),
        )

    def queued(self):
        p = panel.Inspector.__new__(panel.Inspector)
        p.w = self.window()
        p.ui = Mock()
        p.rows = Mock()
        p.data = p.request = p.menu = None
        p.number = 0
        p.bound = self.owner
        p.newer = p.older = p.scroll = Mock()
        p.draw = Mock()
        p.load(0)
        return p, p.w.async_call.call_args.args

    def test_late_navigation_and_cancel(self):
        p, (read, finish) = self.queued()
        data = read()
        p.w.generation += 1
        finish(data)
        p.draw.assert_not_called()
        p, (read, finish) = self.queued()
        p.reset()
        with self.assertRaises(Reject):
            read()
        finish(data)
        p.draw.assert_not_called()

    def test_revoked_before_callback(self):
        self.move_to_project()
        p, (read, finish) = self.queued()
        data = read()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        finish(data)
        p.draw.assert_not_called()
        p.w.close_inspector.assert_called_once()
        with self.assertRaises(Reject):
            self.read()

    def test_old_record_after_run_change(self):
        p, (read, finish) = self.queued()
        data = read()
        with self.store.tx() as db:
            row = tasks.load(db, self.key, "workbench", local=True)
            row["run"] = uid()
            tasks.save(db, row)
        finish(data)
        p.draw.assert_not_called()
        p.w.close_inspector.assert_called_once()


if __name__ == "__main__":
    unittest.main()
