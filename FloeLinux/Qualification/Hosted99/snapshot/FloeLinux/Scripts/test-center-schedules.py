#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Owner-only task-center schedule list. Synthetic clock, projects and worker."""

from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch

fixture = runpy.run_path(str(Path(__file__).with_name("test-schedule-runs.py")))["Runs"]
import schedule_panel
import schedule_runs as runs
import task_schedule
import workbench
from store import Store, uid


class DetailReturn(unittest.TestCase):
    def setUp(self):
        self.w = w = Mock(center=True, closed=False, busy=False, temp=False, center_scope=None,
                          state=dict(taskSchedules=True, projects=[dict(id="p")]), schedule_window=None)
        w.selection.editing = w.selection.applying = False
        w.project_name.return_value = "Lab"
        w.modal.return_value = Mock(), Mock()
        self.ui = ui = Mock()
        ui.tr = lambda en, zh: en
        self.buttons = {}
        self.listing = listing = Mock()
        listing.get_sensitive.return_value = True
        listing.set_sensitive.side_effect = lambda value: setattr(listing.get_sensitive, "return_value", value)
        ui.box.side_effect = lambda *a, **kw: listing if a == (True, 10) else Mock()

        def button(title, fn, *args, **kwargs):
            self.buttons[title] = fn
            return Mock()

        ui.button.side_effect = button
        self.requests = []
        w.async_call.side_effect = lambda work, done: self.requests.append(done)
        self.item = runs.Entry("p", "thread", "task", "run", "v1", "Title", "active", 123, None, None)
        schedule_panel.show_center(w, ui)
        self.poll = ui.glib.timeout_add.call_args.args[1]
        self.requests.pop()(((self.item,), False))
        self.old = self.buttons["Open chat"]

    def open_detail(self):
        child = Mock()
        with patch.object(runs, "current_entry", return_value=True), patch.object(
            schedule_panel, "show", return_value=child
        ):
            self.buttons["Title"]()
        self.assertEqual(child.connect.call_args.args[0], "unrealize")
        return child.connect.call_args.args[1]

    def test_close_fences_prior_read_and_refreshes_before_next_poll(self):
        self.poll()
        late = self.requests.pop()
        close = self.open_detail()
        close()
        self.assertFalse(self.listing.get_sensitive())
        self.ui.label.return_value.set_text.assert_called_with("Updating…")
        late(((self.item,), False))
        self.assertFalse(self.listing.get_sensitive())
        self.poll()
        self.assertEqual(len(self.requests), 1)
        updated = self.item._replace(state="cancelled", revision="v2", due=None)
        with patch.object(runs, "current_entry", return_value=True) as check:
            self.old()
            self.requests.pop()(((updated,), False))
            self.assertTrue(self.listing.get_sensitive())
            self.old()
            check.assert_not_called()
            self.w.select.assert_not_called()
            self.buttons["Open chat"]()
            check.assert_called_once_with(self.w.root, updated)
            self.w.select.assert_called_once_with("p", "task", history=True)

    def test_unchanged_rows_reused_and_scope_change_still_blocks(self):
        close = self.open_detail()
        self.ui.clear.reset_mock()
        close()
        self.requests.pop()(((self.item,), False))
        self.assertTrue(self.listing.get_sensitive())
        self.assertIs(self.old, self.buttons["Open chat"])
        self.ui.clear.assert_not_called()
        with patch.object(runs, "current_entry", return_value=False) as check:
            self.old()
            check.assert_called_once_with(self.w.root, self.item)
        self.w.select.assert_not_called()
        self.w.center = False
        self.requests.pop()(((self.item,), False))
        close()
        self.assertFalse(self.requests)
        self.w.select.assert_not_called()


class Center(unittest.TestCase):
    for name in ("setUp", "native", "call", "start", "read", "run_one", "bind", "count",
                 "command", "post", "status", "tick", "change", "scope", "fire"):
        locals()[name] = getattr(fixture, name)

    def entries(self, *projects, offset=0):
        return runs.schedules(self.store.root, projects or (self.grant,), offset)

    def valid(self, item):
        return runs.current_entry(self.store.root, item)

    def test_empty_and_pause_resume(self):
        self.assertEqual(self.entries(), ((), False))
        self.post(self.command(text="Do not reveal this instruction"))
        (item,), more = self.entries()
        self.assertFalse(more)
        self.assertNotIn("reveal", repr(item))
        self.assertEqual((item.state, item.due, item.last), ("active", self.now+5, None))
        self.post(self.command("pause"))
        self.assertFalse(self.valid(item))
        self.assertEqual(self.entries()[0][0].state, "paused")
        self.post(self.command("resume"))
        self.assertNotEqual(item, self.entries()[0][0])
        self.post(self.command("cancel"))
        self.assertEqual(self.entries()[0][0].state, "cancelled")
        self.assertEqual(self.count(), 1)

    def test_local_project_and_personal(self):
        self.post(self.command())
        personal = self.native(action="compose", mode="start", projectID=None, ordinary=True,
                               taskMode="chat", operationID=uid(), files=[], text="personal")
        self.worker.next_task()
        self.bind(personal)
        self.post(self.command())
        self.assertEqual(len(self.entries(None, self.grant)[0]), 2)
        self.assertEqual(self.entries(None)[0][0].project, None)
        self.assertEqual(self.entries()[0][0].project, self.grant)
        self.assertFalse(self.entries(uid())[0])

    def test_draft_and_reopen(self):
        d = workbench.draft(self.store, self.grant, self.t["id"])
        initial = workbench.draft(self.store, self.grant, self.t["id"], dict(d, content="keep", cursor=4, anchor=1))
        source, (new, _) = self.fire(2)
        (item,), _ = self.entries()
        self.assertEqual((item.task, item.run, item.outcome), (new.task, new.run, "completed"))
        self.assertTrue(self.valid(item))
        self.assertEqual(runs.recent(*source, new)[1], "agent reply")
        reopened = Store(self.store.root)
        self.assertEqual(workbench.draft(reopened, self.grant, self.t["id"]), initial)
        self.assertEqual(self.entries()[0][0], item)
        self.assertFalse(self.valid(item._replace(run=uid())))
        self.assertEqual(self.count(), 3)

    def test_revoked_same_name(self):
        self.post(self.command())
        (item,), _ = self.entries()
        with self.store.tx() as db:
            new = self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.assertFalse(self.valid(item))
        self.assertFalse(self.entries(self.grant, new)[0])

    def test_replaced_root(self):
        self.post(self.command())
        (item,), _ = self.entries()
        self.root.rename(self.base / "old")
        self.root.mkdir()
        self.assertFalse(self.valid(item))
        self.assertFalse(self.entries()[0])

    def test_archived_and_deleted(self):
        self.post(self.command())
        (item,), _ = self.entries()
        with self.store.tx() as db:
            db.execute("INSERT OR REPLACE INTO desktop_threads VALUES(?,?,NULL,0,1,?)",
                       (self.grant, item.thread, uid()))
        self.assertFalse(self.valid(item))
        self.assertFalse(self.entries()[0])
        with self.store.tx() as db:
            db.execute("DELETE FROM desktop_threads")
            db.execute("DELETE FROM tasks WHERE id=?", (item.task,))
        self.assertFalse(self.valid(item))
        self.assertFalse(self.entries()[0])

    def test_wrong_origin(self):
        self.post(self.command())
        (item,), _ = self.entries()
        self.change(item.task, webOrigin=uid())
        self.assertFalse(self.valid(item))
        self.assertFalse(self.entries()[0])

    def test_page_and_broken_record(self):
        self.post(self.command())
        first = self.entries()[0][0]
        self.bind(self.run_one(self.start(prompt="other"), "agent"))
        self.post(self.command(due=self.now+10))
        with patch.object(runs, "LIMIT", 1):
            self.assertEqual(self.entries(), ((first,), True))
            (other,), more = self.entries(offset=1)
            self.assertFalse(more)
            self.assertNotEqual(first, other)
        with self.store.tx() as db:
            db.execute("UPDATE task_schedules SET body=? WHERE thread=?", (b"bad", first.thread))
        self.assertFalse(self.valid(first))
        self.assertEqual(self.entries(), ((other,), False))

    def test_replacement_or_rename(self):
        self.post(self.command())
        (item,), _ = self.entries()
        with self.store.tx() as db:
            db.execute("INSERT OR REPLACE INTO desktop_threads VALUES(?,?,?,0,0,?)",
                       (self.grant, item.thread, "renamed", uid()))
        self.assertFalse(self.valid(item))
        self.assertEqual(self.entries()[0][0].title, "renamed")
        with self.store.tx() as db:
            plan = task_schedule.read(db, item.thread)
            task_schedule.save(db, dict(plan, run=uid()))
        self.assertFalse(self.entries()[0])


del fixture

if __name__ == "__main__":
    unittest.main()
