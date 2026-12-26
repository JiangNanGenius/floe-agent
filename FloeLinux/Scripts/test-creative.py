#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Offline desktop checks with synthetic objects and a temporary library."""
import io
import sys
import tempfile
import unittest
from pathlib import Path
from threading import Event

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import creative_store as canvas


class CreativeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.folder = self.root / "creative"
        self.library = canvas.Library(self.folder)

    def test_edit_reopen_trash_restore(self):
        board, assets = canvas.blank("Trip")
        with io.BytesIO() as data:
            Image.new("RGB", (160, 90), "navy").save(data, "PNG")
            canvas.add(board, assets, raw=data.getvalue())
        key = canvas.add(board, assets, text="Floe")
        canvas.move(board, key, 12, 0)
        b, files, version, _, png = self.library.commit(board, assets, 0)
        fresh = canvas.Library(self.folder)
        self.assertEqual(fresh.load(b["id"]), (b, files, version))
        path = self.root / "Trip.floeCanvas"
        canvas.export_new(path, canvas.pack(b, files), ".floeCanvas")
        self.assertRaises(FileExistsError, canvas.export_new, path, b"replacement", ".floeCanvas")
        self.assertEqual(canvas.unpack(canvas.read_local(path)), (b, files))
        with Image.open(io.BytesIO(png)) as rendered:
            self.assertEqual(rendered.size, canvas.BASE)
            rendered.verify()
        fresh.trash(b["id"], version, True)
        self.assertFalse(fresh.rows())
        self.assertRaises(canvas.Problem, self.library.commit, b, files, version)
        fresh.trash(b["id"], fresh.rows(True)[0][2], False)
        self.assertEqual(fresh.load(b["id"])[:2], (b, files))

    def test_canvas_names_reject_truncation_and_allow_correction(self):
        from unittest.mock import Mock
        import creative_panel

        for action in ("create", "rename"):
            with self.subTest(action=action):
                view = object.__new__(creative_panel.Creative)
                view.ui = Mock()
                view.t = lambda en, zh: en
                view.popup = Mock()
                view.generation = 0
                view.closed = view.hidden = False
                view.library = self.library
                view.edit = Mock()
                view.run = lambda work, done: done(work())
                if action == "rename":
                    view.current = self.library.commit(*canvas.blank("Original"), 0)[:4]
                before = self.library.rows()
                getattr(view, action)()
                field = view.ui.gtk.Entry.return_value
                limit = view.ui.gtk.Entry.call_args.kwargs.get("max_length") or None
                submit = view.ui.button.call_args.args[1]
                title = "图" * 95 + "Z"
                field.get_text.return_value = (title + "1")[:limit]
                submit()
                view.popup.return_value.close.assert_not_called()
                field.set_text.assert_not_called()
                self.assertEqual(self.library.rows(), before)
                callbacks = dict(call.args for call in field.connect.call_args_list)
                hint = view.ui.label.return_value
                warning = hint.set_text.call_args.args[0]
                hint.get_text.return_value = warning
                hint.set_text.reset_mock()
                field.grab_focus.reset_mock()
                for invalid in (title + "2", "  ", "a\u200bb"):
                    field.get_text.return_value = invalid
                    callbacks["changed"](field)
                    hint.set_text.assert_not_called()
                field.get_text.return_value = (" " + title + " ")[:limit]
                hint.get_text.return_value = "Different error"
                callbacks["changed"](field)
                hint.set_text.assert_not_called()
                hint.get_text.return_value = warning
                callbacks["changed"](field)
                hint.set_text.assert_called_once_with("")
                field.grab_focus.assert_not_called()
                view.edit.assert_not_called()
                self.assertEqual(self.library.rows(), before)
                callbacks["activate"](field)
                view.edit.assert_called_once()
                board, _, version, _, _ = view.edit.call_args.args[0]
                if action == "rename":
                    self.assertEqual(board["id"], view.current[0]["id"])
                saved, _, actual = canvas.Library(self.folder).load(board["id"])
                self.assertEqual((saved["name"], actual), (title, version))
                self.assertEqual(actual, 2 if action == "rename" else 1)

    def test_search_visible_snapshots(self):
        board, assets = canvas.blank("Trip")
        canvas.add(board, assets, text="Floe 旅行")
        board, _, version, _, _ = self.library.commit(board, assets, 0)
        for query in ("TRIP", "floe", "旅行"):
            matches = self.library.catalog(False, 0, query)
            self.assertEqual([row[:3] for row in matches], [(board["id"], "Trip", version)])
        self.assertFalse(self.library.catalog(False, 0, "Other"))
        self.library.trash(board["id"], version, True)
        self.assertFalse(self.library.catalog(False, 0, "Trip"))

    def test_cancel_and_invalid_input(self):
        event = Event()
        event.set()
        library = canvas.Library(self.folder, event)
        self.assertRaises(canvas.Problem, library.commit, *canvas.blank("Cancelled"), 0)
        self.assertFalse(self.library.rows())
        path = self.root / "cancelled.png"
        self.assertRaises(canvas.Problem, canvas.export_new, path, b"unpublished", ".png", event)
        self.assertFalse(path.exists())
        self.assertRaises((ValueError, canvas.zipfile.BadZipFile), canvas.unpack, b"broken")


if __name__ == "__main__":
    unittest.main()
