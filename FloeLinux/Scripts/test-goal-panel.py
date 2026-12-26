#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local-only goal requests must not serialize the task editor."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
from goal_panel import Goals, definition, request
from store import Reject


class Panel(unittest.TestCase):
    def setUp(self):
        self.form = dict(objective="Verify", criteria=["first", "second"])
        self.detail = dict(id="task", projectID="project", run="run", files=["secret"], text="draft",
                           goal=dict(actions=["confirm", "edit", "continue"], revision="one", **self.form))

    def test_form(self):
        self.assertEqual(definition(" Verify ", "first\nsecond "), self.form)
        for bad in ("", "a\na", "文" * 342, "\n".join(map(str, range(9)))):
            self.assertIsNone(definition("check", bad))
        self.assertIsNone(definition("文" * 2731, "ok"))

    def test_start_binding(self):
        def build(project=None, draft="D"):
            return request(project, None, "start", dict(self.form, files=["secret"], text="draft"), "M", draft)
        first = build()
        self.assertIsNone(first["projectID"])
        self.assertEqual(first, build())
        self.assertEqual(set(first), {"projectID", "action", "mode", "operationID", "objective", "criteria",
                                     "confirmed", "modelBinding"})
        self.assertNotEqual(first["operationID"], build("grant")["operationID"])
        self.assertNotEqual(first["operationID"], build(draft="other")["operationID"])

    def test_scope_and_review(self):
        def build(change, checked=None, project="project"):
            return request(project, self.detail, change, dict(self.form, checked=checked), "M", "D")
        with self.assertRaises(ValueError):
            build("stop")
        with self.assertRaises(ValueError):
            build("continue", project=None)
        for checked in ([True, False], [True], [], [1, 1]):
            with self.assertRaises(ValueError):
                build("confirm", checked)
        self.assertTrue(build("confirm", [True, True])["confirmed"])
        first = build("continue")
        self.assertTrue(first["confirmed"])
        self.assertEqual(set(first), {"projectID", "task", "run", "action", "mode", "operationID",
                                     "goalRevision", "confirmed", "change"})
        self.detail["goal"]["revision"] = "two"
        self.assertNotEqual(first["operationID"], build("continue")["operationID"])


class GoalForm(unittest.TestCase):
    def open_form(self, change="start", project="project"):
        w = self.w = Mock(page="task", temp=False, busy=False, closed=False, generation=1, project=project,
                          task=None, state=dict(goalExecution=True, modelBinding="model"), snapshot=None,
                          edit=dict(operationID="original"), files=["private.txt"] if project else [])
        w.contents.return_value = "parent"
        w.scope_available.return_value = True
        w.flush.return_value = True
        self.dialog = dialog = Mock()
        self.col = Mock()
        dialog.get_visible.return_value = True
        signals = {}
        dialog.connect.side_effect = lambda sig, f: signals.setdefault(sig, f)

        def close():
            if signals["close-request"](dialog):
                return
            dialog.get_visible.return_value = False
            signals["unrealize"](dialog)

        dialog.close.side_effect = close
        w.modal.return_value = (dialog, self.col)
        ui = Mock()
        ui.tr = lambda en, zh: en
        buttons = {}

        def button(title, cb, **kw):
            buttons[title] = cb
            return Mock()

        ui.button.side_effect = button
        self.fields = [Mock(), Mock()]
        ui.gtk.TextView.side_effect = self.fields
        for field, value in zip(self.fields, ("New goal", "One\nTwo")):
            field.get_buffer().get_bounds.return_value = (0, 0)
            field.get_buffer().get_text.return_value = value
        panel = Goals(w, ui)
        if change == "edit":
            w.task = "task"
            w.snapshot = dict(id=w.task, run="run", projectID=project,
                              goal=dict(objective="old", criteria=["old"], state="paused",
                                        revision="revision", actions=["edit"]))
        else:
            panel.creating = True
        w.render.side_effect = lambda: panel.render(w.snapshot)
        w.render()
        panel.open(change, panel.bound)
        self.watch = ui.glib.timeout_add.call_args.args[1]
        self.submit = buttons["Start" if change == "start" else "Save"]
        self.submit()
        self.submit()
        w.async_call.assert_called_once()
        self.col.set_sensitive.assert_called_with(False)
        dialog.close()
        self.assertTrue(dialog.get_visible())
        self.assertTrue(self.watch())

    def reply(self, value):
        before = dict(self.w.edit)
        work, done = self.w.async_call.call_args.args
        self.w.call.side_effect = None
        if isinstance(value, Exception):
            self.w.call.side_effect = value
        else:
            self.w.call.return_value = value
        try:
            response = work()
        except (Reject, OSError):
            response = None
        done(response)
        self.assertFalse(self.w.busy)
        self.assertNotIn("files", self.w.call.call_args.kwargs)
        self.assertEqual(self.w.edit, before)

    def test_refused_form_must_be_explicitly_retried(self):
        for change in ("start", "edit"):
            for project in (None, "project"):
                with self.subTest(change=change, project=project):
                    self.open_form(change, project)
                    self.reply(Reject("unavailable"))
                    self.assertTrue(self.dialog.get_visible() and self.watch())
                    self.col.set_sensitive.assert_called_with(True)
                    self.w.async_call.assert_called_once()
                    first = self.w.call.call_args.kwargs
                    self.fields[0].get_buffer().get_text.return_value = "Changed"
                    self.submit()
                    self.assertEqual(self.w.async_call.call_count, 2)
                    self.reply(dict(projectID=project, id="task", run="run"))
                    second = self.w.call.call_args.kwargs
                    self.assertEqual(second["objective"], "Changed")
                    self.assertNotEqual(first["operationID"], second["operationID"])
                    self.assertFalse(self.dialog.get_visible())
                    self.assertEqual(self.w.select.call_count, int(change == "start"))

    def test_same_values_use_original_receipt(self):
        self.open_form()
        self.reply(Reject("conflict"))
        self.assertTrue(self.dialog.get_visible())
        self.w.async_call.assert_called_once()
        first = self.w.call.call_args.kwargs
        self.submit()
        self.reply(dict(projectID="project", id="new", run="run"))
        self.assertEqual(first, self.w.call.call_args.kwargs)
        self.w.select.assert_called_once_with("project", "new")

    def test_lost_or_wrong_receipt_is_copy_only(self):
        for value in (OSError(), dict(projectID="other", id="task", run="run"),
                      dict(projectID="project", id="other", run="run"),
                      dict(projectID="project", id="task", run="different")):
            with self.subTest(value=value):
                self.open_form("edit")
                self.reply(value)
                self.assertTrue(self.dialog.get_visible() and self.watch())
                for field in self.fields:
                    field.set_editable.assert_called_with(False)
                    field.get_buffer().set_text.assert_called_once()
                self.submit()
                self.w.async_call.assert_called_once()
                self.w.select.assert_not_called()
                self.dialog.close()
                self.assertFalse(self.dialog.get_visible())

    def test_stale_editor_never_restores_or_selects(self):
        for change in ("project", "revision", "permission", "draft", "model", "refused"):
            with self.subTest(change=change):
                self.open_form("edit" if change == "revision" else "start")
                if change == "project":
                    self.w.project = "other"
                elif change == "revision":
                    self.w.snapshot["goal"]["revision"] = "new"
                    self.w.render()
                elif change == "permission":
                    self.w.scope_available.return_value = False
                elif change == "draft":
                    self.w.edit["operationID"] = "next"
                elif change == "model":
                    self.w.state["modelBinding"] = "next"
                self.reply(Reject("notShared") if change == "refused" else dict(projectID="project", id="task", run="run"))
                self.assertFalse(self.watch())
                self.assertFalse(self.dialog.get_visible())
                self.w.select.assert_not_called()
                self.submit()
                self.w.async_call.assert_called_once()


if __name__ == "__main__":
    unittest.main()
