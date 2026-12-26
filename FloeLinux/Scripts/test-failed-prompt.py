#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real local task/draft transactions, synthetic worker and headless Window callbacks."""

from pathlib import Path
import runpy
import sqlite3
import sys
import time
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop
import desktop_ops as ops
import tasks
import workbench as wb
from store import Reject, Store, uid


class Failed(unittest.TestCase):
    setUp = base["Modes"].setUp
    native = runpy.run_path(str(Path(__file__).with_name("test-plan-execution.py")))["Plans"].native
    start = base["Modes"].start
    read = base["Modes"].read
    call = base["Modes"].call

    def finish(self, t, phase="failed", **changes):
        with self.store.tx() as db:
            row = wb.get_task(self.store, db, t["id"])
            row.update(changes)
            tasks.finish(db, row, phase)
        return ops.request(self.store, dict(mode="read", task=t["id"]))

    def home(self):
        return wb.draft(self.store, self.grant, None)

    def deny(self, t):
        with self.assertRaises(Reject):
            ops.edit_failed(self.store, t, None)

    def test_actual_failure_edit_restart_and_explicit_send_once(self):
        original = "  始\n" + "内容" * 1500 + "\n末  "
        t = self.start("chat", original)
        # Unsuccessful provider response after launch, not a hand-labelled failed task.
        self.engine.write_text("#!/usr/bin/env python3\ninput()\n")
        self.assertTrue(self.worker.next_task())
        failed = self.read(t)
        self.assertEqual(failed["status"], "failed")
        w, pending = self.window(failed)
        w.edit_failed()
        w.edit_failed()
        self.assertEqual(len(pending), 1)
        pending.pop()()
        self.assertIsNone(w.task)
        self.assertEqual((w.project, w.contents(), w.task_mode), (self.grant, original, "chat"))
        w.input.grab_focus.assert_called_once()
        self.assertFalse(self.worker.next_task())
        self.store = Store(self.store.root)
        self.assertEqual(self.home()["content"], original)
        self.assertEqual(self.read(t)["failedPrompt"], "occupied")
        self.deny(failed)
        w.buf.set_text("修订稿")
        w.changed()
        w.submit()
        w.submit()
        self.assertEqual(len(pending), 1)
        pending.pop()()
        self.assertNotEqual(w.task, t["id"])
        self.assertEqual(self.home()["content"], "")
        self.engine.write_text("#!/usr/bin/env python3\n" + base["ENGINE"])
        self.assertTrue(self.worker.next_task())
        self.assertFalse(self.worker.next_task())
        new = self.read(dict(id=w.task))
        self.assertEqual((new["prompt"], new["status"], new["taskMode"]), ("修订稿", "completed", "chat"))
        self.assertFalse(new.get("failedPrompt"))
        self.assertEqual(self.read(t)["status"], "failed")
        self.assertEqual(len(self.native(action="desktop")["tasks"]), 2)

    def test_oversize_follow_keeps_saved_draft_and_accepts_exact_limit(self):
        completed = self.finish(self.start("chat"), "completed", output="reply")
        w, pending = self.window(completed)
        w.files = [self.call("attach", path="read.txt")]
        exact = "中" * 5460 + "🌊"
        w.buf.set_text(exact + " ")
        w.changed()
        self.assertTrue(w.flush())
        saved = wb.draft(self.store, w.project, w.task)
        self.assertEqual(saved["content"], exact + " ")
        self.assertEqual(saved["files"], w.files)
        w.submit()
        w.message_size_hint.set_visible.assert_called_with(True)
        self.assertFalse(w.send.get_sensitive())
        self.assertFalse(pending)
        self.assertEqual(wb.draft(self.store, w.project, w.task), saved)
        w.buf.set_text(exact)
        w.changed()
        w.message_size_hint.set_visible.assert_called_with(False)
        self.assertTrue(w.send.get_sensitive())
        w.submit()
        w.submit()
        self.assertEqual(len(pending), 1)
        pending.pop()()
        self.assertNotEqual(w.task, completed["id"])
        self.assertEqual(self.read(completed)["nextTask"], w.task)

    def test_personal_and_direct_follow(self):
        t = ops.request(
            self.store,
            dict(
                mode="start",
                projectID=None,
                ordinary=True,
                operationID=uid(),
                files=[],
                text="wrong earlier prompt",
            ),
        )
        completed = self.finish(t, "completed", output="wrong prior answer")
        child = ops.request(
            self.store,
            dict(mode="follow", task=t["id"], run=t["run"], projectID=None, operationID=uid(), text="  末轮\n"),
        )
        failed = self.finish(child, output="ignored error")
        self.assertFalse(completed.get("failedPrompt"))
        ops.edit_failed(self.store, failed, None)
        self.assertEqual(wb.draft(self.store, None, None)["content"], "  末轮\n")

    def test_locked_commit_can_retry_without_navigating(self):
        failed = self.finish(self.start())
        w, pending = self.window(failed)
        # The read has completed. A different writer now owns the database.
        w.call = Mock(return_value=failed)
        w.edit_failed()
        with self.store.tx():
            before = time.monotonic()
            pending.pop()()
            elapsed = time.monotonic() - before
        self.assertLess(elapsed, 0.3)
        self.assertEqual(w.task, failed["id"])
        self.assertIsNone(self.home()["revision"])
        self.assertTrue(w.sync_failed())
        w.edit_failed()
        pending.pop()()
        self.assertIsNone(w.task)
        self.assertEqual(w.contents(), failed["prompt"])

    def test_archived_or_newer_result_cannot_use_late_offer(self):
        failed = self.finish(self.start())
        with self.store.tx() as db:
            db.execute(
                "INSERT INTO desktop_threads VALUES(?,?,?,0,1,?)", (self.grant, failed["id"], "title", uid())
            )
        self.deny(failed)
        self.assertFalse(self.read(failed).get("failedPrompt"))
        newer = self.finish(self.start())
        self.finish(newer, "completed")
        self.deny(newer)
        self.assertIsNone(self.home()["revision"])

    def test_unchanged_other_project_attachments_and_source_aba(self):
        other = next(p["id"] for p in self.native(action="desktop")["projects"] if p["id"] != self.grant)
        # An unrelated project's chips are not part of this editor.
        with self.store.tx() as db:
            wb.draft_table(db)
            wb._put(db, other, wb.FILES, dict(files=[dict(path="unrelated")]))
        failed = self.finish(self.start())
        task = failed["id"]
        draft = wb.draft(self.store, self.grant, task)
        updated = wb.draft(self.store, self.grant, task, draft)
        self.deny(failed)
        current = self.read(failed)
        self.deny(current)
        ops.edit_failed(self.store, current, updated["revision"])
        self.assertEqual(wb.draft(self.store, other, None)["files"], [dict(path="unrelated")])
        self.assertEqual(self.home()["files"], [])
        self.assertEqual(self.home()["content"], current["prompt"])

    def test_not_a_user_failure(self):
        self.assertFalse(self.finish(self.start("plan")).get("failedPrompt"))
        for phase in ("interrupted", "blocked", "completed", "cancelled", "running"):
            self.assertFalse(self.finish(self.start(), phase).get("failedPrompt"), phase)
        for fields in (
            dict(nativeInput=None),
            dict(uncertain=[{}]),
            dict(nextTask=uid()),
            dict(stop=uid()),
            dict(queue=[dict(id=uid(), text="next")]),
            dict(backlog=[dict(id=uid(), text="next")]),
            dict(sourcePlan=uid()),
            dict(webOrigin={}),
            dict(prompt="other"),
            dict(run=uid()),
        ):
            self.assertFalse(self.finish(self.start(), **fields).get("failedPrompt"), fields.keys())
        for value in ("⟨credential:" + uid() + "⟩", "Authorization: Bearer example", "api_key = example"):
            self.assertFalse(self.finish(self.start(prompt=value)).get("failedPrompt"))
        self.assertIsNone(self.home()["revision"])

    def test_attachment_never_read_or_downgraded(self):
        item = self.call("attach", path="read.txt")
        t = self.call("start", operationID=uid(), text="read", files=[item])
        (self.root / "read.txt").unlink()
        with (
            patch.object(ops, "read_attachment", side_effect=AssertionError),
            patch.object(ops, "attachment_prompt", side_effect=AssertionError),
        ):
            failed = self.finish(t)
            self.assertEqual(failed["failedPrompt"], "attachments")
            self.deny(failed)
            self.assertFalse(self.finish(t, attachments=[]).get("failedPrompt"))
        self.assertIsNone(self.home()["revision"])

    def test_empty_draft_changed_and_existing_text_or_files(self):
        failed = self.finish(self.start())
        for task in (failed["id"], None):
            for value in (" ", ""):
                d = wb.draft(self.store, self.grant, task)
                wb.draft(self.store, self.grant, task, dict(d, content=value))
                self.deny(failed)
                if value:
                    self.assertEqual(self.read(failed)["failedPrompt"], "occupied")
                else:
                    failed = self.read(failed)
        item = self.call("attach", path="read.txt")
        wb.draft(self.store, self.grant, None, dict(self.home(), files=[item]))
        self.deny(failed)
        self.assertEqual(self.home()["files"], [item])
        self.assertEqual(self.read(failed)["failedPrompt"], "occupied")

    def test_stale_empty_home_revision(self):
        failed = self.finish(self.start())
        wb.draft(self.store, self.grant, None, self.home())
        self.deny(failed)
        self.assertEqual(self.home()["content"], "")

    def test_replaced_root_revocation_and_changed_model(self):
        failed = self.finish(self.start())
        moved = self.root.with_name("moved")
        self.root.rename(moved)
        self.root.mkdir()
        self.deny(failed)
        self.root.rmdir()
        moved.rename(self.root)
        with self.store.tx() as db:
            Store.update(db, model="different")
        self.deny(failed)
        self.assertFalse(self.read(failed).get("failedPrompt"))
        with self.store.tx() as db:
            Store.update(db, model="synthetic")
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.deny(failed)
        self.assertEqual(wb.draft(self.store, None, None)["content"], "")

    def test_commit_failure(self):
        failed = self.finish(self.start())
        with self.store.tx() as db:
            db.execute(
                "CREATE TRIGGER abort_draft BEFORE INSERT ON desktop_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END"
            )
        with self.assertRaises(sqlite3.Error):
            ops.edit_failed(self.store, failed, None)
        self.assertIsNone(self.home()["revision"])

    def window(self, detail):
        desktop.zh = False
        w = desktop.Window.__new__(desktop.Window)
        w.task, w.project, w.root = detail["id"], detail["projectID"], self.store.root
        w.state, w.snapshot = self.native(action="desktop"), detail
        w.page = "task"
        w.generation = 1
        w.overrides, w.expanded = {}, set()
        w.mode_names = dict(agent="Agent", chat="Chat", plan="Plan")
        w.preferences = dict(mode="agent")
        w.composing = w.closed = w.busy = False
        w.failed_request = w.temp = w.saved_selection = w.home_selection = None
        for key in (
            "failed_button",
            "input",
            "send",
            "feed",
            "body",
            "buf",
            "banner",
            "pages",
            "selection",
            "hint",
            "message_size_hint",
            "sidebar",
            "remember",
            "refresh",
            "restore_scroll",
            "close_inspector",
            "queue_save",
            "render",
        ):
            setattr(w, key, Mock())
        w.reader, w.goals = Mock(origin=None), Mock(creating=False)
        w.body.get_visible.return_value = w.feed.get_visible.return_value = True
        w.buf.get_bounds.return_value = (0, 0)
        w.buf.set_text.side_effect = lambda value: setattr(w.buf.get_text, "return_value", value)
        w.buf.get_iter_at_mark.return_value.get_offset.side_effect = lambda: len(w.contents())
        w.send.set_sensitive.side_effect = lambda value: setattr(w.send.get_sensitive, "return_value", value)
        w.load_draft()
        w.call = self.native
        pending = []
        w.async_call = lambda work, done: pending.append(lambda: done(work()))
        return w, pending

    def test_late_page_change_typing_and_narrow_inspector(self):
        failed = self.finish(self.start())
        for key, value in (
            ("page", "center"),
            ("generation", 2),
            ("task", uid()),
            ("closed", True),
            ("project", None),
            ("temp", object()),
            ("composing", True),
            ("files", [{}]),
        ):
            w, pending = self.window(failed)
            w.edit_failed()
            setattr(w, key, value)
            pending.pop()()
            w.input.grab_focus.assert_not_called()
        for view in ("feed", "body"):
            w, pending = self.window(failed)
            w.edit_failed()
            widget = getattr(w, view)
            widget.get_visible.return_value = False
            w.sync_failed()
            widget.get_visible.return_value = True
            pending.pop()()
            w.input.grab_focus.assert_not_called()
        w, pending = self.window(failed)
        w.edit_failed()
        w.buf.set_text("other")
        pending.pop()()
        self.assertEqual(w.contents(), "other")
        self.assertIsNone(self.home()["revision"])

    def test_two_windows_and_stale_result(self):
        failed = self.finish(self.start())
        w, pending = self.window(failed)
        w.edit_failed()
        wb.draft(self.store, self.grant, None, dict(self.home(), content="Other"))
        pending.pop()()
        self.assertEqual(w.task, failed["id"])
        self.assertEqual(self.home()["content"], "Other")
        w.input.grab_focus.assert_not_called()


if __name__ == "__main__":
    unittest.main()
