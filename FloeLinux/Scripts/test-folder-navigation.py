#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Pane-local folder navigation. Mock GTK to probe obsolete callbacks and scope boundaries."""

from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
from library_panel import Files


class Navigation(unittest.TestCase):
    def setUp(self):
        self.w = w = Mock()
        w.state = {"projects": [dict(id=x, files=True, name="Lab") for x in ("a", "b")]}
        w.project, w.task, w.page = "a", None, "files"
        w.closed = w.temp = False
        w.inspector.allowed.return_value = True
        w.win.get_focus.return_value.is_ancestor.return_value = True
        self.ui = ui = Mock()
        ui.gdk.KEY_Up, ui.gdk.KEY_KP_Up = 1, 2
        ui.gdk.ModifierType.ALT_MASK = 8
        ui.gtk.accelerator_get_default_mod_mask.return_value = 15
        self.p = p = Files(w, ui)
        p.project, p.owner, p.folder = "a", ("a", None), "one/two"
        p.page.get_mapped.return_value = True
        p.open = Mock()
        p.reload = Mock()

    def key(self, mods=8, key=1):
        return self.p.key(None, key, 0, mods)

    def test_ancestor_and_keyboard_focus(self):
        for source, target in (("one/two", "one"), ("one", "")):
            self.p.folder = source
            self.assertTrue(self.key())
            self.p.open.assert_called_with("a", target, None)
        self.assertEqual(self.p.reload.grab_focus.call_count, 2)
        self.p.folder = ""
        self.assertFalse(self.key())
        self.assertEqual(self.p.open.call_count, 2)

    def test_preview_goes_to_containing_directory(self):
        self.p.file = "one/two/file.md"
        self.assertTrue(self.key(key=2))
        self.p.open.assert_called_once_with("a", "one/two", None)

    def test_project_chooser_independent_of_composer(self):
        self.p.project = "b"
        self.assertTrue(self.p.navigate(0, ""))
        self.p.open.assert_called_once_with("b", "", None)
        self.assertEqual(self.w.project, "a")

    def test_focus_and_modifiers(self):
        for mods in (0, 1, 4, 9, 12):
            self.assertFalse(self.key(mods))
        self.assertFalse(self.key(key=3))
        self.w.win.get_focus.return_value.is_ancestor.return_value = False
        self.assertFalse(self.key())
        self.p.open.assert_not_called()

    def test_modal_and_composition(self):
        self.w.inspector.allowed.return_value = False
        self.assertFalse(self.key())
        self.assertFalse(self.p.navigate(0, ""))
        self.w.inspector.allowed.return_value = True
        self.p.preedit = True
        self.assertFalse(self.key())
        self.assertFalse(self.p.navigate(0, ""))
        self.p.open.assert_not_called()

    def test_inspector_owner(self):
        self.p.fixed = True
        self.w.page, self.w.inspector_open = "task", True
        self.assertTrue(self.key())
        self.w.task = "another"
        self.assertFalse(self.key())
        self.w.task, self.w.project = None, "b"
        self.assertFalse(self.key())
        self.w.project, self.w.inspector_open = "a", False
        self.assertFalse(self.key())
        self.p.open.assert_called_once_with("a", "one", None)

    def test_stale_hidden_revoked(self):
        self.p.generation += 1
        self.assertFalse(self.p.navigate(0, ""))
        self.p.page.get_mapped.return_value = False
        self.assertFalse(self.key())
        self.p.page.get_mapped.return_value = True
        self.w.page = "tools"
        self.assertFalse(self.key())
        self.w.page = "files"
        self.w.state["projects"][0]["files"] = False
        self.assertFalse(self.key())
        self.p.open.assert_not_called()


    def preview(self):
        self.ui.tr = lambda en, zh: en
        self.w.project_name = lambda row: row["name"]
        self.p.projects = self.p.permitted()
        self.p.file = "one/two/record.docx"
        self.p.root_link = Mock()

    def test_label_change_leaves_editor_generation_intact(self):
        self.preview()
        self.w.state["projects"][0] = dict(id="a", files=True, name="Orders")
        self.p.invalidate()
        self.assertEqual(self.p.generation, 0)
        self.assertEqual(self.p.file, "one/two/record.docx")
        self.w.space_root.assert_called_once_with("Orders")
        self.p.root_link.set_tooltip_text.assert_called_once_with("Go to Project Root · Orders")
        self.ui.clear.assert_not_called()

    def test_other_label_change_updates_disambiguation_in_inspector(self):
        self.p.fixed = True
        self.preview()
        self.w.state["projects"][1] = dict(id="b", files=True, name="Other")
        self.p.invalidate()
        self.assertEqual(self.p.generation, 0)
        self.assertEqual(self.p.projects["b"]["name"], "Other")
        self.p.root_link.get_child().get_last_child().set_text.assert_called_once_with("Lab")
        self.w.space_root.assert_not_called()

    def test_rename_does_not_mask_scope_change(self):
        for change in (dict(folder="/other"), dict(id="changed"), dict(files=False)):
            with self.subTest(change=change):
                self.w.state["projects"][0] = dict(id="a", files=True, name="Lab")
                self.p = Files(self.w, self.ui, fixed=True)
                self.p.project = "a"
                self.preview()
                self.w.state["projects"][0] = dict(id="a", files=True, name="New") | change
                self.p.invalidate()
                self.assertGreater(self.p.generation, 0)
                self.assertIsNone(self.p.file)
                self.assertIsNone(self.p.root_link)

    def test_project_picker_still_refreshes(self):
        self.p.projects = self.p.permitted()
        self.p.project = None
        self.p.choose = Mock()
        self.w.state["projects"][0] = dict(id="a", files=True, name="New")
        self.p.invalidate()
        self.p.choose.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
