#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the real copy editor callbacks without a display."""

from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
import reading_panel


class Window:
    def __init__(self):
        self.closed = False
        self.signals = {}
        self.focus = None

    def connect(self, signal, callback):
        self.signals.setdefault(signal, []).append(callback)

    def get_focus(self):
        return self.focus

    def close(self):
        if self.closed or any(cb(self) for cb in self.signals.get("close-request", [])):
            return
        self.closed = True
        for cb in self.signals.get("unrealize", []):
            cb(self)


class Copy(unittest.TestCase):
    def setUp(self):
        browser = self.browser = Mock()
        ui, w = self.ui, self.w = browser.ui, browser.window
        w.closed, w.page, w.project, w.task, w.generation = False, "files", "a", "turn", 1
        self.dialog = Window()
        self.windows = [self.dialog]
        self.actions = {}
        self.current = True

        def modal(title, parent=None, **kw):
            if parent is None:
                return self.dialog, Mock()
            self.assertIs(parent, self.dialog)
            self.assertEqual(title, "Discard Unsaved Changes?")
            self.windows.append(Window())
            return self.windows[-1], Mock()

        def button(title, callback, *args, **kw):
            self.actions[title] = callback
            return Mock()

        ui.tr = lambda en, zh: en
        ui.button.side_effect = button
        w.modal.side_effect = modal
        self.layout = ui.margins.return_value
        self.layout.get_sensitive.return_value = True
        self.layout.set_sensitive.side_effect = lambda v: setattr(self.layout.get_sensitive, "return_value", v)
        self.buf = ui.gtk.TextView.return_value.get_buffer.return_value
        self.buf.get_bounds.return_value = (0, 1)
        self.buf.set_text.side_effect = lambda s: setattr(self.buf.get_text, "return_value", s)
        self.name = ui.gtk.Entry.return_value
        self.name.get_text.return_value = "another.docx"
        self.open_editor("a")

    def open_editor(self, project):
        browser = self.browser
        browser.fixed, browser.project, browser.generation = False, project, 3
        fields = [dict(id=str(i), label=str(i), text=value, editable=True)
                  for i, value in enumerate(("First", "Second"))]
        reading_panel.copy_editor(browser, project, "memo.docx", {"view": dict(fields=fields, kind="docx")},
                                  lambda: self.current)

    def select(self, index):
        options = self.ui.gtk.DropDown.new_from_strings.return_value
        options.get_selected.return_value = index
        options.connect.call_args.args[1]()

    def prompt(self):
        self.buf.set_text("Edited")
        self.dialog.close()
        self.assertFalse(self.dialog.closed)
        return self.windows[-1]

    def test_no_change_or_reverted(self):
        self.buf.set_text("Edited")
        self.select(1)
        self.select(0)
        self.buf.set_text("First")
        self.dialog.close()
        self.assertTrue(self.dialog.closed)
        self.assertEqual(len(self.windows), 1)

    def test_other_field_keep_and_explicit_discard(self):
        self.buf.set_text("Edited")
        self.select(1)
        self.dialog.close()
        self.dialog.close()
        self.assertEqual(len(self.windows), 2)
        old = self.actions["Discard Changes"]
        self.actions["Save a copy"]()
        self.w.async_call.assert_not_called()
        self.actions["Keep Editing"]()
        self.assertTrue(self.windows[-1].closed)
        self.assertFalse(self.dialog.closed)
        self.select(0)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.dialog.close()
        old()
        self.assertFalse(self.dialog.closed)
        self.actions["Discard Changes"]()
        self.assertTrue(self.dialog.closed)
        self.w.async_call.assert_not_called()

    def test_close_prompt_keeps_edits(self):
        self.prompt().close()
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.assertEqual(self.name.get_text(), "another.docx")

    def test_save_conflict_and_retry(self):
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.dialog.close()
        self.actions["Save a copy"]()
        self.assertEqual(len(self.windows), 1)
        self.assertFalse(self.dialog.closed)
        self.w.async_call.assert_called_once()
        self.w.async_call.call_args.args[1](None)
        self.dialog.close()
        self.actions["Keep Editing"]()
        self.assertEqual(self.buf.get_text(), "Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1]("another.docx")
        self.assertTrue(self.dialog.closed)
        self.assertEqual(len(self.windows), 2)
        self.browser.open.assert_called_once_with(
            "a", self.browser.folder, "another.docx", preview_filter=self.browser.preview_filter
        )

    def test_office_copy_keeps_receipt_and_return_location(self):
        target = reading_panel.local.OfficeCopy("a", "docs/copy.docx", (1, 2))
        self.browser.folder = "docs"
        self.browser.preview_filter = (("source", (4, 9)), ("memo", 4, 1), "docs/memo.docx", 274.5)
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1](target)
        self.browser.open.assert_called_once_with(
            "a", "docs", target.path, saved_copy=target, preview_filter=self.browser.preview_filter
        )

    def test_revoke_while_prompt_visible(self):
        prompt = self.prompt()
        self.current = False
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.dialog.closed)
        self.assertTrue(prompt.closed)
        self.actions["Discard Changes"]()
        self.w.async_call.assert_not_called()

    def test_space_copy_survives_hidden_conversation_revoke(self):
        self.dialog.close()
        self.dialog = Window()
        self.open_editor("b")
        prompt = self.prompt()
        self.w.generation += 1
        watch = self.ui.glib.timeout_add.call_args.args[1]
        self.assertTrue(watch())
        self.assertFalse(prompt.closed)
        self.actions["Keep Editing"]()
        self.assertEqual(self.buf.get_text(), "Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1]("another.docx")
        self.browser.open.assert_called_once_with(
            "b", self.browser.folder, "another.docx", preview_filter=self.browser.preview_filter
        )

    def test_space_copy_still_expires_with_its_own_pane_or_route(self):
        self.dialog.close()
        for field in ("panel", "task", "access"):
            with self.subTest(field=field):
                self.dialog = Window()
                self.open_editor("b")
                self.buf.set_text("Edited")
                self.w.generation += 1
                if field == "panel":
                    self.browser.generation += 1
                elif field == "task":
                    self.w.task = "other"
                else:
                    self.current = False
                self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
                self.assertTrue(self.dialog.closed)
                self.actions["Save a copy"]()
                self.w.async_call.assert_not_called()

    def test_owner_change_during_save(self):
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.w.generation += 1
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.w.async_call.call_args.args[1]("late.docx")
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
