#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Temporary local Office copies, real grants, fake registered applications."""

from dataclasses import replace
from pathlib import Path
import os
import runpy
import unittest
from unittest.mock import Mock, patch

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

    def test_picker_expires_before_gio_handoff(self):
        from attachment_selection import listing
        controls = runpy.run_path(str(Path(__file__).with_name("test-workspace-reveal.py")))["Controls"]
        for preview in (False, True):
            for event in ("cancel", "aba", "close", "current"):
                with self.subTest(preview=preview, event=event):
                    ui_case = controls()
                    ui_case.root, ui_case.pid = self.store.root, self.grant
                    ui_case.row = dict(id=self.grant, name="Lab", folder=str(self.root), files=True)
                    ui_case.harness("en")
                    w, ui, browser = ui_case.w, ui_case.ui, ui_case.browser
                    w.task, w.snapshot = "a", {"run": "same", "title": "Report"}
                    w.copy_guard, w.composing = None, False
                    ui_case.manager.get_display_name.return_value = "Viewer"
                    ui.gio.AppInfo.get_all_for_type.return_value = []
                    ui.gtk.SearchEntry.return_value.get_text.return_value = ""
                    dialog, _ = w.modal.return_value
                    signals = {}
                    dialog.connect.side_effect = signals.__setitem__
                    # Hold unrealize back until the late result has been delivered.
                    dialog.close.side_effect = lambda: signals.get("close-request", lambda *_: False)(dialog)
                    if preview:
                        browser.open(self.grant, "docs", self.name)
                        ui_case.run_job()
                    else:
                        row = dict(name=self.path.name, folder=False)
                        page = listing(w.root, self.grant, "docs", dict(entries=[row], limited=False))
                        browser.open(self.grant, "docs", prepared_root=page)
                    ui_case.buttons["Open With…"].click()
                    inspect, loaded = ui_case.queue.pop()
                    choice = inspect()
                    if event == "cancel":
                        ui_case.buttons["Cancel"].click()
                        loaded(choice)
                        self.assertNotIn("Default · Viewer", ui_case.buttons)
                    else:
                        loaded(choice)
                        ui_case.buttons["Default · Viewer"].click()
                        work, done = ui_case.queue.pop()
                        seen, real = [], os.lstat

                        def last_stat(path, *args, **kwargs):
                            info = real(path, *args, **kwargs)
                            if path == self.path:
                                seen.append(True)
                                if event == "aba":
                                    for task in ("b", "a"):
                                        w.task = task
                                        w.generation += 1
                                elif event == "close":
                                    dialog.close()
                            return info

                        with patch.object(os, "lstat", last_stat):
                            if event == "current":
                                self.assertTrue(work())
                            else:
                                with self.assertRaisesRegex(Reject, "^cancelled$"):
                                    work()
                        self.assertEqual(seen, [True])
                        done(True if event == "current" else None)
                    if event == "current":
                        self.assertEqual([args[0] for args in ui_case.requests], [[self.path.as_uri()]])
                        ui_case.complete()
                    else:
                        ui_case.manager.launch_uris_async.assert_not_called()
                    signals["unrealize"](dialog)
                    self.assertFalse(ui_case.queue or ui_case.idle)
                    self.assertEqual(self.get(self.grant), self.saved)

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


class OfficeConflict(unittest.TestCase):
    get, save, prepare = Quote.get, Quote.save, Quote.setUp

    def setUp(self):
        self.prepare()
        self.key = next(f["id"] for f in self.snapshot["view"]["fields"] if f["editable"])
        self.name = "docs/Call.docx"
        self.path = self.root / self.name
        self.leaf = "Call-note.docx"
        self.target = self.path.with_name(self.leaf)
        self.edits = {self.key: "集合 18:00 · 带备用麦"}
        original = local.docs.render_copy(self.name, self.snapshot["data"], {self.key: "集合 18:00"})
        self.path.write_bytes(original)
        self.snapshot = self.read()
        self.external = local.docs.render_copy(self.name, original, {self.key: "集合 18:30"})
        incoming = self.path.with_name("replacement.docx")
        incoming.write_bytes(self.external)
        incoming.replace(self.path)

    def read(self, decision=None):
        return local.read_document(self.store.root, self.grant, self.name, lambda: True, expected=decision)

    def attempt(self, decision=None, *, review=True, live=lambda: True):
        return local.copy_document(self.store.root, self.grant, self.name, self.snapshot, self.leaf,
                                   self.edits, live, receipt=True, review=review, confirmed=decision)

    def decision(self):
        self.assertFalse(self.target.exists())
        conflict = self.attempt()
        self.assertIsInstance(conflict, local.OfficeConflict)
        self.untouched()
        return conflict

    def untouched(self):
        self.assertFalse(self.target.exists())
        self.assertFalse(list(self.path.parent.glob(".floe-copy-*")))
        self.assertEqual(self.get(self.grant), self.saved)

    def activation(self):
        return local.copy_activation(self.store.root, self.grant, self.name, self.snapshot["office_owner"],
                                     self.snapshot["stamp"][0])

    def test_activation_accepts_external_change_not_a_rebuilt_folder(self):
        # setUp replaced the original leaf after opening it.
        with patch.object(local, "read_file", side_effect=AssertionError), \
                patch.object(local.docs, "preview", side_effect=AssertionError):
            proof = self.activation()
            with patch.object(local, "parent", side_effect=AssertionError), \
                    patch.object(local, "binding", side_effect=AssertionError):
                self.assertTrue(local.copy_activation_current(self.store.root, self.grant, self.name,
                                                              self.snapshot["office_owner"], proof))
            self.path.parent.rename(self.root / "previous")
            self.path.parent.mkdir()
            with self.assertRaises(Reject):
                self.activation()
        self.untouched()

    def test_activation_replaced_root(self):
        self.root.rename(self.root.with_name("held"))
        self.root.mkdir()
        with self.assertRaises(Reject):
            self.activation()
        self.assertFalse(self.target.exists())

    def test_activation_busy_revoke_and_regrant(self):
        proof = self.activation()

        def deliver():
            return local.copy_activation_current(self.store.root, self.grant, self.name,
                                                 self.snapshot["office_owner"], proof)

        with self.store.tx():
            with self.assertRaises(local.sqlite3.OperationalError):
                self.activation()
            self.assertFalse(deliver())
        self.assertTrue(deliver())
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0 WHERE grantID=?", (self.grant,))
        self.assertFalse(deliver())
        with self.assertRaises(Reject):
            self.activation()
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.assertFalse(deliver())
        with self.assertRaises(Reject):
            self.activation()
        self.assertFalse(self.target.exists())

    def test_reject_then_explicit_copy_preserves_both_versions(self):
        with self.assertRaises(Reject):
            self.attempt(review=False)
        decision = self.decision()
        receipt = self.attempt(decision)
        self.assertIsInstance(receipt, local.OfficeCopy)
        self.assertEqual(receipt.path, "docs/Call-note.docx")
        self.assertEqual(self.path.read_bytes(), self.external)
        original = self.read()
        copied = local.read_document(self.store.root, self.grant, receipt.path, lambda: True)
        self.assertEqual(receipt.stamp, copied["stamp"])
        self.assertIn("集合 18:30", original["content"])
        self.assertNotIn("备用麦", original["content"])
        self.assertIn(self.edits[self.key], copied["content"])
        self.assertNotIn("18:30", copied["content"])
        self.assertEqual(self.get(self.grant), self.saved)
        with self.assertRaises(FileExistsError):
            self.attempt(decision)
        self.assertEqual(copied["data"], self.target.read_bytes())
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_different_name_edits_or_cancel_need_a_new_decision(self):
        decision = self.decision()
        self.leaf = "Else.docx"
        with self.assertRaises(Reject):
            self.attempt(decision)
        self.assertFalse(self.path.with_name(self.leaf).exists())
        self.leaf = self.target.name
        self.edits[self.key] += "!"
        with self.assertRaises(Reject):
            self.attempt(decision)
        with self.assertRaises(Reject):
            self.attempt(live=lambda: False)
        self.untouched()

    def test_replacement_between_confirmation_and_save_or_reload(self):
        decision = self.decision()
        loaded = self.read(decision)
        valid = lambda: local.reload_current(self.store.root, self.grant, self.name, decision, loaded)
        self.assertTrue(valid())
        self.path.rename(self.path.with_name("earlier.docx"))
        self.path.write_bytes(self.external)
        self.assertFalse(valid())
        with self.assertRaises(Reject):
            self.attempt(decision)
        with self.assertRaises(Reject):
            self.read(decision)
        self.untouched()

    def test_changed_during_reload(self):
        decision = self.decision()
        preview = local.docs.preview

        def replaced(*args):
            value = preview(*args)
            self.path.write_bytes(self.snapshot["data"])
            return value

        with patch.object(local.docs, "preview", side_effect=replaced) as called:
            with self.assertRaises(Reject):
                self.read(decision)
            called.assert_called_once()
        self.untouched()

    def test_changed_at_publication(self):
        decision = self.decision()
        save = local.docs.save_copy

        def replace_source(fd, name, data, *, before_link):
            def changed():
                self.path.write_bytes(self.snapshot["data"])
                before_link()
            return save(fd, name, data, before_link=changed)

        with patch.object(local.docs, "save_copy", side_effect=replace_source) as called:
            with self.assertRaises(Reject):
                self.attempt(decision)
            called.assert_called_once()
        self.untouched()

    def test_late_owner_loss_removes_stage(self):
        decision = self.decision()
        seen = []

        def active():
            if list(self.path.parent.glob(".floe-copy-*")):
                seen.append(True)
                return False
            return True

        with self.assertRaisesRegex(Reject, "cancelled"):
            self.attempt(decision, live=active)
        self.assertEqual(seen, [True])
        self.untouched()

    def test_directory_rebuilt_and_link_rejected(self):
        decision = self.decision()
        held = self.root / "held"
        self.path.parent.rename(held)
        self.path.parent.mkdir()
        stored = held / self.path.name
        self.path.symlink_to(stored)
        with self.assertRaises((OSError, Reject)):
            self.attempt(decision)
        self.path.unlink()
        stored.rename(self.path)
        with self.assertRaises(Reject):
            self.attempt()
        self.untouched()

    def test_same_path_new_grant_does_not_inherit_editor(self):
        decision = self.decision()
        loaded = self.read(decision)
        old = self.grant
        with self.store.tx() as db:
            self.grant = self.store.grant(db, "workbench", self.project, "Lab", self.root, True,
                                          False, workbench=True)
        self.assertFalse(local.reload_current(self.store.root, old, self.name, decision, loaded))
        with self.assertRaises(Reject):
            self.attempt(decision)
        with self.assertRaises(Reject):
            self.attempt()
        self.assertFalse(self.target.exists())

    def test_unusable_source_or_invalid_edit_does_not_authorize_save(self):
        self.edits[self.key] = "line\nbreak"
        with self.assertRaises(ValueError):
            self.attempt()
        self.edits[self.key] = "Call time 18:00 · Bring a spare mic."
        self.path.rename(self.path.with_name("held.docx"))
        self.path.symlink_to(self.path.with_name("held.docx"))
        with self.assertRaises((Reject, OSError)):
            self.attempt()
        self.untouched()


del Quote  # Avoid rediscovering the imported fixture tests.

if __name__ == "__main__":
    unittest.main()
