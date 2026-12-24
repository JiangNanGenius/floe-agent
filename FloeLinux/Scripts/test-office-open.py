#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Temporary local Office copies, real grants, fake registered applications."""

from dataclasses import replace
from pathlib import Path
import os
import runpy
import unittest
from unittest.mock import Mock

Quote = runpy.run_path(str(Path(__file__).with_name("test-office-quote.py")))["Quote"]
from store import Reject
import workspace_reveal as reveal
import local_reading as local


class Handoff(unittest.TestCase):
    get, save, prepare = Quote.get, Quote.save, Quote.setUp

    def setUp(self):
        self.prepare()
        self.original = self.path.read_bytes()
        self.sent = []
        field = next(f for f in self.snapshot["view"]["fields"] if f["editable"])
        self.ticket = local.copy_document(self.store.root, self.grant, self.name, self.snapshot, "副本 ?#.docx",
                                          {field["id"]: "Edited"}, lambda: True, receipt=True)
        self.target = self.root / self.ticket.path

    def dispatch(self, active=lambda: True, ticket=None):
        row = self.ticket
        reveal._dispatch(self.store.root, self.grant, str(self.root), row.path, row.stamp,
                         active, self.sent.append, saved=ticket or row)

    def refused(self, *args, **kwargs):
        with self.assertRaises((Reject, OSError, ValueError)):
            self.dispatch(*args, **kwargs)
        self.assertFalse(self.sent)

    def test_copy_only(self):
        self.assertFalse(self.sent)
        self.assertTrue(reveal.matches(self.ticket, self.grant, self.ticket.path, self.ticket.stamp))
        self.assertFalse(reveal.matches(self.ticket, self.second, self.ticket.path, self.ticket.stamp))
        self.refused(ticket=replace(self.ticket, project=self.second))
        self.refused(ticket=replace(self.ticket, path=self.name))
        self.dispatch()
        self.assertEqual(self.sent, [self.target.as_uri()])
        self.assertEqual(self.path.read_bytes(), self.original)
        self.assertNotEqual(self.target.read_bytes(), self.original)
        self.assertEqual(self.saved, self.get(self.grant))

    def test_changed(self):
        self.target.write_bytes(self.target.read_bytes())
        self.refused()

    def test_replaced(self):
        content = self.target.read_bytes()
        self.target.rename(self.target.with_suffix(".old"))
        self.target.write_bytes(content)
        self.refused()

    def test_links(self):
        os.link(self.target, self.target.with_suffix(".old"))
        self.refused()
        self.target.unlink()
        self.target.symlink_to(self.path)
        self.refused()

    def test_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.refused()

    def test_move_root(self):
        self.root.rename(self.root.with_name("previous"))
        self.root.mkdir()
        self.refused()

    def test_cancel_and_late(self):
        self.refused(lambda: False)
        events = iter([True, True, False])
        self.refused(lambda: next(events, False))
        self.assertEqual(self.saved, self.get(self.grant))

    def test_late_rewrite(self):
        calls = []
        def active():
            calls.append(True)
            if len(calls) == 3:
                self.target.write_bytes(b"other")
            return True
        self.refused(active)

    def test_handlers(self):
        gio = Mock()
        info = gio.AppInfo
        default, other, url_only = Mock(), Mock(), Mock()
        for app in (default, other):
            app.equal.side_effect = lambda item, owner=app: item is owner
        url_only.supports_files.return_value = url_only.supports_uris.return_value = False
        other.supports_files.return_value = False
        other.supports_uris.return_value = True
        info.get_default_for_type.return_value = default
        info.get_all_for_type.return_value = [other, default, url_only]
        for ext in ("docx", "pptx", "xlsx"):
            self.assertEqual(reveal.applications(gio, "copy." + ext), [(default, True), (other, False)])
        info.get_default_for_type.return_value = None
        info.get_all_for_type.return_value = []
        self.assertEqual(reveal.applications(gio, self.ticket.path), [])
        self.assertFalse(default.launch_uris_async.called)


del Quote  # Avoid rediscovering the imported fixture tests.

if __name__ == "__main__":
    unittest.main()
