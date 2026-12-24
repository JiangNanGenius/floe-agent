#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Verify native, read-only draft preview and exact removal with local SQLite grants."""

from pathlib import Path
import os
import runpy
import sqlite3
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import desktop_ops
import draft_attachment as item
import workbench
from store import Reject, Store, uid


class Preview(unittest.TestCase):
    get = base["Drafts"].get

    def setUp(self):
        base["Drafts"].setUp(self)
        self.folder = self.root / "docs"
        self.folder.mkdir()
        self.body = "中文内容\n\n  line two\n"
        self.path = self.folder / "read.txt"
        self.path.write_text(self.body)
        with self.store.tx() as db:
            self.meta = desktop_ops.read_attachment(
                desktop_ops.binding(self.store, db, self.grant), "docs/read.txt"
            )[0]
        self.row = self.save([self.first_file, self.meta])

    def save(self, files):
        change = dict(self.get(self.grant), files=files, content="未发送的草稿", cursor=4, anchor=1,
                      taskMode="chat", operationID=uid())
        return workbench.draft(self.store, self.grant, None, change)

    def view(self, action="read", *, project=None, index=1, active=lambda: True):
        return item.original(self.store.root, project or self.grant, self.row["revision"],
                             index, self.meta, action, active)

    def detach(self):
        return item.remove(self.store.root, self.grant, self.row, 1, self.meta)

    def clear_all(self):
        return item.remove_all(self.store.root, self.grant, self.row, self.row["files"])

    def test_clear_only_this_draft(self):
        workbench.draft(self.store, self.second, None, dict(self.get(self.second), files=[self.second_file]))
        self.row = self.get(self.grant)
        with patch.object(desktop_ops, "read_attachment", side_effect=AssertionError):
            saved = self.clear_all()
        self.assertEqual(saved["files"], [])
        for key in ("content", "anchor", "cursor", "taskMode", "project"):
            self.assertEqual(saved[key], self.row[key])
        self.assertEqual(self.get(self.second)["files"], [self.second_file])
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, None), saved)
        self.assertEqual(self.path.read_text(), self.body)
        with self.assertRaises(Reject):
            self.clear_all()

    def snapshot(self):
        return item.local_reading.read_document(self.store.root, self.grant, self.meta["path"], lambda: True)

    def change(self, before, snapshot, remove, *, project=None):
        return item.change_preview(self.store.root, project or self.grant, before,
                                   self.meta["path"], snapshot, remove=remove)

    def test_preview_round_trip(self):
        workbench.draft(self.store, self.second, None, dict(self.get(self.second), files=[self.second_file]))
        other = self.get(self.grant)
        snap = self.snapshot()
        current = dict(other, content="新的一行 🧊", cursor=5, anchor=1)
        removed = self.change(current, snap, True)
        self.assertEqual(removed["files"], [self.first_file])
        self.assertNotEqual(removed["operationID"], current["operationID"])
        self.assertEqual(removed, workbench.draft(Store(self.store.root), self.grant, None))
        with self.assertRaises(Reject):
            self.change(current, snap, True)
        added = self.change(removed, snap, False)
        self.assertEqual(added["files"], other["files"])
        for field in ("content", "cursor", "anchor", "taskMode", "project"):
            self.assertEqual(removed[field], current[field])
            self.assertEqual(added[field], current[field])
        with self.assertRaises(Reject):
            self.change(added, snap, False)
        self.assertEqual(self.get(self.second)["files"], [self.second_file])
        self.assertEqual(self.path.read_text(), self.body)
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_preview_invalidated_click(self):
        from types import SimpleNamespace as NS
        from unittest.mock import Mock

        snap = self.snapshot()
        action = Mock(get_mapped=lambda: True, get_sensitive=lambda: True)
        window = NS(project=self.grant, task=None, edit=self.row, temp=None, closed=False, busy=False,
                    composing=False, files=self.row["files"].copy(), goals=NS(creating=False),
                    state={"projects": [{"id": self.grant, "files": True}]},
                    inspector=NS(allowed=lambda: True), root=self.store.root,
                    draft_values=Mock(return_value=self.row), navigate=Mock())
        ui = NS(tr=lambda en, zh: en, button=Mock(return_value=action))
        browser = NS(window=window, ui=ui, owner=(self.grant, None), preedit=False)
        current = Mock(return_value=True)
        item.file_action(browser, Mock(), Mock(), self.grant, self.meta["path"], snap, current)
        caption, invoke = ui.button.call_args.args[:2]
        self.assertEqual(caption, "Remove Attachment")
        current.return_value = False
        invoke()
        current.return_value = True
        window.task = uid()
        invoke()
        window.task = None
        window.files.pop()
        invoke()
        window.draft_values.assert_not_called()
        window.navigate.assert_not_called()
        self.assertEqual(self.get(self.grant), self.row)

    def test_preview_modified_or_replaced(self):
        snap = self.snapshot()
        self.path.unlink()
        self.path.write_text(self.body)
        for preview in (snap, self.snapshot()):
            with self.assertRaises(Reject):
                self.change(self.row, preview, True)
        self.assertEqual(self.get(self.grant), self.row)
        # A stale reference can still be removed from the original chip.
        row = self.detach()
        with self.assertRaises(Reject):
            self.change(row, snap, False)
        self.assertEqual(self.get(self.grant), row)

    def test_preview_scope_and_revocation(self):
        snap = self.snapshot()
        with self.assertRaises(Reject):
            self.change(self.row, snap, True, project=self.second)
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0 WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.change(self.row, snap, True)
        self.assertEqual(self.get(self.grant), self.row)

    def test_preview_writes_are_atomic(self):
        snap = self.snapshot()
        newer = self.save(self.row["files"])
        with self.assertRaises(Reject):
            self.change(self.row, snap, True)
        for remove in (True, False):
            row = newer if remove else self.change(newer, snap, True)
            with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("locked")):
                with self.assertRaises(sqlite3.OperationalError):
                    self.change(row, snap, remove)
            self.assertEqual(self.get(self.grant), row)

    def test_clear_conflict(self):
        for grant, files in ((self.second, self.row["files"]), (self.grant, []), (self.grant, [self.meta])):
            with self.assertRaises(Reject):
                item.remove_all(self.store.root, grant, self.row, files)
        changed = self.save([self.meta])
        with self.assertRaises(Reject):
            self.clear_all()
        self.assertEqual(self.get(self.grant), changed)

    def test_clear_after_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.clear_all()

    def test_clear_write_failure(self):
        with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("locked")):
            with self.assertRaises(sqlite3.OperationalError):
                self.clear_all()
        self.assertEqual(self.get(self.grant), self.row)

    def test_original_read_and_folder(self):
        self.store = Store(self.store.root)
        self.assertEqual(self.view(), self.body)
        (self.folder / "another.txt").write_text("unrelated")
        (self.folder / ".private").write_text("hidden")
        (self.folder / "symlink").symlink_to("read.txt")
        (self.folder / "secret.txt").write_text("hidden")
        with patch.object(desktop_ops, "read_attachment", wraps=desktop_ops.read_attachment) as read:
            self.assertEqual(self.view("folder"), ([dict(name="another.txt", folder=False)], False))
            self.assertEqual([c.args[1] for c in read.call_args_list], ["docs/read.txt"])
        self.assertEqual(self.get(self.grant), self.row)
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_changed_same_size_and_mtime(self):
        before = self.path.stat()
        self.path.write_bytes(b"x"*before.st_size)
        os.utime(self.path, ns=(before.st_atime_ns, before.st_mtime_ns))
        for action in ("read", "folder", "check"):
            with self.assertRaises(Reject):
                self.view(action)

    def test_removed_file_detaches_without_read(self):
        self.path.unlink()
        with self.assertRaises(OSError):
            self.view()
        with patch.object(desktop_ops, "read_attachment", side_effect=AssertionError):
            saved = self.detach()
        self.assertEqual(saved["files"], [self.first_file])
        for k in ("content", "cursor", "anchor", "taskMode", "project"):
            self.assertEqual(saved[k], self.row[k])
        self.assertNotEqual(saved["operationID"], self.row["operationID"])
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, None), saved)
        self.assertEqual(self.get(self.second)["files"], [])
        with self.assertRaises(Reject):
            self.detach()

    def test_other_grant_and_index(self):
        with self.assertRaises(Reject):
            self.view(project=self.second)
        with self.assertRaises(Reject):
            self.view(index=0)
        with self.assertRaises(Reject):
            item.remove(self.store.root, self.grant, self.row, 0, self.meta)
        with self.assertRaises(Reject):
            item.remove(self.store.root, self.second, self.row, 1, self.meta)
        self.assertEqual(self.get(self.grant), self.row)

    def test_other_window_and_concurrent_remove(self):
        new = self.save([self.meta])
        for call in (self.view, self.detach):
            with self.assertRaises(Reject):
                call()
        self.assertEqual(self.get(self.grant), new)

    def test_corrupt_version_and_hash(self):
        for meta in ({k: v for k, v in self.meta.items() if k != "version"},
                     dict(self.meta, sha256="0"*64)):
            self.meta = meta
            self.row = self.save([self.first_file, meta])
            for action in ("read", "folder"):
                with self.assertRaises(Reject):
                    self.view(action)

    def test_cancel_after_read(self):
        flag = [True]
        old = desktop_ops.read_attachment

        def delayed(*args):
            value = old(*args)
            flag[0] = False
            return value

        with patch.object(desktop_ops, "read_attachment", delayed), self.assertRaises(Reject):
            self.view(active=lambda: flag[0])
        self.assertFalse(flag[0])

    def test_nested_project_and_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Lab", self.folder, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.view("folder")
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        for call in (self.view, self.detach):
            with self.assertRaises(Reject):
                call()

    def test_swap_parent(self):
        before = self.root / "before"
        self.folder.rename(before)
        self.folder.symlink_to(before, target_is_directory=True)
        with self.assertRaises((Reject, OSError)):
            self.view()

    def test_draft_write_failure(self):
        with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("locked")):
            with self.assertRaises(sqlite3.OperationalError):
                self.detach()
        self.assertEqual(self.row, self.get(self.grant))


if __name__ == "__main__":
    unittest.main()
