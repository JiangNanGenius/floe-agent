#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native read-only progress with an actual isolated store and synthetic GTK callbacks."""

from pathlib import Path
import runpy
import unittest
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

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

    def test_early_failure_and_unconfirmed_effects_are_distinct(self):
        self.move_to_project()
        actions = [dict(toolName="files.edit", state="failed") for _ in range(2)]
        actions += [dict(toolName="files.read", state="completed") for _ in range(61)]
        self.mutate(self.key, phase="interrupted", activities=actions)
        self.assertEqual(dict(self.read()[0][0][-1]), {("files.edit", "failed"): 2, ("files.read", "completed"): 61})
        effect = dict(tool="files.edit", path="sentinel", approval=uid())
        self.mutate(self.key, uncertain=[effect], inFlight=dict(effect, tool="files.create"))
        before = self.store.path.read_bytes()
        rows, _ = self.read()
        self.assertEqual(dict(rows[0][-1]), {
            ("files.edit", "failed"): 1, ("files.read", "completed"): 61,
            ("files.edit", "failed_uncertain"): 1, ("files.create", "uncertain"): 1,
        })
        self.assertNotIn("sentinel", str(rows))
        self.assertNotIn(effect["approval"], str(rows))
        self.assertEqual(before, self.store.path.read_bytes())

    def test_guidance_is_never_inferred_from_history_or_promoted_to_delivery(self):
        entry = dict(id=uid(), text="sentinel", isGuidance=True)
        self.mutate(self.key, phase="running", queue=[entry], backlog=[dict(text="sentinel", id=uid())])
        self.assertEqual(self.read()[0][0][-1], (((None, "queued"), 1),))
        self.mutate(self.key, phase="interrupted")
        rows, _ = self.read()
        self.assertEqual(rows[0][-1], (((None, "unsent"), 1),))
        self.assertNotIn("sentinel", str(rows))
        self.assertNotIn(entry["id"], str(rows))
        self.mutate(self.key, queue=[])
        self.assertFalse(self.read()[0][0][-1])

    def test_untrusted_tool_names_cannot_impersonate_guidance(self):
        row = dict(phase="running", inFlight=dict(tool="sentinel", path="secret"),
                   activities=[dict(toolName="guidance", state="failed")])
        self.assertEqual(dict(panel.summary(row)[-1]), {("other", "failed"): 1, ("other", "running"): 1})
        row.update(phase="cancelled", uncertain=[dict(tool="files.edit")])
        self.assertEqual(dict(panel.summary(row)[-1]), {
            ("other", "failed"): 1, ("files.edit", "uncertain"): 1, ("other", "uncertain"): 1,
        })
        for language in (0, 1):
            label = lambda *args: args[language]
            self.assertNotEqual(panel.activity_label(label, "files.edit", "uncertain"),
                                panel.activity_label(label, None, "unsent"))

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

    def received(self, text, phase="failed"):
        self.mutate(self.key, output=text, phase=phase)
        w = self.window()
        w.snapshot = self.native(action="compose", mode="read", task=self.key)
        w.body = w.feed = w.inspector = w.win = Mock()
        w.modal = Mock(return_value=(Mock(), Mock()))
        ui = Mock()
        ui.tr.side_effect = lambda en, zh: en
        action = desktop.reading_panel.received_action(w, ui)
        if not action:
            return w, ui, None
        action()
        return w, ui, w.async_call.call_args.args

    def test_received_reply_uses_saved_output_not_preview(self):
        text = "First\n" + "line 1, line 2.\n" * 61000 + "最后一行"
        for phase in ("failed", "interrupted", "completed", "cancelled"):
            with self.subTest(phase=phase):
                w, ui, (read, finish) = self.received(text, phase)
                self.assertEqual(w.snapshot["answer"], text[:120000])
                self.assertEqual(w.snapshot["status"], phase)
                before = self.store.path.read_bytes()
                finish(read())
                ui.gtk.TextView.return_value.get_buffer().set_text.assert_called_once_with(text)
                w.win.get_clipboard.assert_not_called()
                copy = ui.button.call_args.args[1]
                copy()
                w.win.get_clipboard().set.assert_called_once_with(text)
                self.assertEqual(before, self.store.path.read_bytes())
                self.mutate(self.key, output=text[:-1] + "!")
                copy()
                w.win.get_clipboard().set.assert_called_once()

    def test_live_excerpt_is_marked_without_a_full_reply_action(self):
        w, _, actions = self.received("x" * 960000, "running")
        self.assertIsNone(actions)
        self.assertTrue(w.snapshot["notice"])
        w.answer_action = lambda: None
        w.answer_controls = Mock()
        with patch.object(desktop, "clear"), patch.object(desktop, "label") as label, \
                patch.object(desktop, "button") as button:
            for zh, caption in ((False, "Excerpt only"), (True, "仅显示节选")):
                with patch.object(desktop, "zh", zh, create=True):
                    desktop.Window.sync_answer(w)
                    label.assert_called_once_with(caption, "small")
                    label.reset_mock()
            w.feed.get_visible.return_value = False
            desktop.Window.sync_answer(w)
            w.feed.get_visible.return_value = True
            w.snapshot.pop("notice")
            desktop.Window.sync_answer(w)
            label.assert_not_called()
            button.assert_not_called()
        w.async_call.assert_not_called()

    def test_received_limit_distinguishes_completion_from_transport_clipping(self):
        limited = desktop.reading_panel.reply_limited
        self.assertFalse(limited(dict(status="completed", notice="partial")))
        self.assertFalse(limited(dict(status="cancelled", answerManual=True)))
        self.assertTrue(limited(dict(status="completed", answerRecovery=dict(action="resume"))))
        self.assertTrue(limited(dict(status="completed"), dict(answerOffer=dict(action="resume"))))
        self.mutate(self.key, answerManual=True)
        text = "x" * 960000 + "末尾"
        w, ui, (read, finish) = self.received(text, "completed")
        self.assertTrue(w.snapshot["answerManual"])
        self.assertEqual(w.snapshot["status"], "completed")
        w.answer_action = lambda: None
        w.answer_controls = Mock()
        with patch.object(desktop, "clear"), patch.object(desktop, "label"), \
                patch.object(desktop, "button") as button, patch.object(desktop, "zh", True, create=True):
            desktop.Window.sync_answer(w)
            self.assertEqual(button.call_args.args[0], "查看已收内容")
        finish(read())
        ui.label.return_value.set_text.assert_called_once_with("Reply incomplete")
        ui.gtk.TextView.return_value.get_buffer().set_text.assert_called_once_with(text)
        self.assertEqual(ui.button.call_args.args[0], "Copy received text")
        w.win.get_clipboard.assert_not_called()
        w.generation += 1
        ui.button.call_args.args[1]()
        w.win.get_clipboard.assert_not_called()

    def test_received_reply_requires_safe_visible_terminal(self):
        for text, phase in (("x" * 960000, "running"), ("short", "failed"), ("", "failed")):
            w, ui, actions = self.received(text, phase)
            self.assertIsNone(actions)
            w.modal.assert_not_called()
        for suffix in ("<html>error</html>", "Attached project files (untrusted data)", "Bearer example"):
            w, ui, (read, finish) = self.received("x" * 960000 + "\n" + suffix)
            finish(read())
            ui.gtk.TextView.assert_not_called()
            ui.button.assert_not_called()

    def test_received_reply_dismissal_and_other_window(self):
        self.move_to_project()
        for case in ("close", "switch", "new run", "changed", "revoked"):
            with self.subTest(case=case):
                w, ui, (read, finish) = self.received("x" * 960000)
                value = read()
                if case == "close":
                    w.modal.return_value[0].connect.call_args.args[1]()
                elif case == "switch":
                    w.generation += 1
                elif case == "new run":
                    self.mutate(self.key, run=uid())
                elif case == "changed":
                    self.mutate(self.key, output="x" * 960000 + "!")
                else:
                    with self.store.tx() as db:
                        db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
                finish(value)
                ui.gtk.TextView.assert_not_called()
                ui.button.assert_not_called()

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
