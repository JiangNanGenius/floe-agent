#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Project file selection, native draft atomicity and unchanged submit validation."""

from pathlib import Path
import os
import runpy
import sqlite3
from types import SimpleNamespace as NS
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import attachment_selection as batch
import desktop_ops
import workbench
from store import Store, Reject, uid


class Batch(unittest.TestCase):
    get = base["Drafts"].get

    def setUp(self):
        base["Drafts"].setUp(self)
        self.folder = self.root / "docs"
        self.folder.mkdir()
        self.names = ["docs/%s.txt" % c for c in "abcde"]
        for p in self.names:
            (self.root / p).write_text("合成 " + p)
        self.before = workbench.draft(self.store, self.grant, None, dict(
            self.get(self.grant), files=[self.first_file], content="保留这份草稿", cursor=4, anchor=1,
            taskMode="chat", operationID=uid()))
        self.index = self.listing()

    def listing(self, folder="docs"):
        reply = desktop_ops.request(self.store, dict(mode="files", folder=folder, projectID=self.grant))
        return batch.listing(self.store.root, self.grant, folder, reply)["selection"]

    def selected(self, paths=None):
        return batch.prepare(self.store.root, self.index, paths or self.names[:2])

    def add(self, items):
        return batch.commit(self.store.root, self.grant, self.before, self.index, items)

    def test_atomic_and_duplicates(self):
        files = self.before["files"]
        self.assertEqual(batch.additions(files, ["read.txt", *self.names[:2], *self.names[:2]]), self.names[:2])
        items = self.selected()
        after = self.add(items)
        for k in ("anchor", "cursor", "content", "taskMode", "legacy"):
            self.assertEqual(after[k], self.before[k])
        self.assertNotEqual(after["operationID"], self.before["operationID"])
        self.store = Store(self.store.root)
        self.assertEqual(after["files"], files + items)
        self.assertEqual(self.get(self.grant), after)
        self.assertEqual(self.get(self.second)["files"], [])
        with self.assertRaises(Reject):
            self.add(items)
        self.assertEqual(self.get(self.grant), after)
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_count_and_bytes_include_old(self):
        with self.assertRaises(Reject):
            self.add(self.selected(self.names[:4]))
        for path in self.names[:2]:
            (self.root / path).write_bytes(b"x"*32768)
        self.index = self.listing()
        with self.assertRaises(Reject):
            self.add(self.selected())
        self.assertEqual(self.get(self.grant), self.before)

    def test_invalid_one_keeps_all_out(self):
        for name, value in (("bad.bin", b"\x00"), ("wrong.dat", b"\xff"), ("empty", b""),
                            ("big", b"x"*32769), ("report.docx", b"pretend office")):
            (self.folder / name).write_bytes(value)
            self.index = self.listing()
            with self.assertRaises(batch.ERRORS):
                self.add(self.selected([self.names[0], "docs/"+name]))
            self.assertEqual(self.get(self.grant), self.before)

    def test_changed_same_size_and_timestamp(self):
        items = self.selected()
        path = self.root / self.names[1]
        st = path.stat()
        path.write_bytes(b"x"*st.st_size)
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
        with self.assertRaises(Reject):
            self.selected()
        with self.assertRaises(Reject):
            self.add(items)
        self.assertEqual(self.get(self.grant), self.before)

    def test_old_attachment_not_replaced(self):
        items = self.selected()
        (self.root/"read.txt").write_text("changed")
        with self.assertRaises(Reject):
            self.add(items)
        self.assertEqual(self.get(self.grant), self.before)

    def test_link_folder_and_hidden(self):
        (self.folder / "link").symlink_to(self.root / "read.txt")
        (self.folder / ".hidden").write_text("private")
        self.index = self.listing()
        for name in ("docs/link", "docs", "../read.txt", "read.txt", "docs/.hidden"):
            with self.assertRaises(Reject):
                self.selected([name])
        items = self.selected()
        self.folder.rename(self.root / "old")
        self.folder.symlink_to(self.root / "old")
        with self.assertRaises(batch.ERRORS):
            self.add(items)

    def test_removed_and_outdated(self):
        items = self.selected()
        (self.root / self.names[1]).unlink()
        with self.assertRaises(batch.ERRORS):
            self.add(items)
        self.assertEqual(self.get(self.grant), self.before)

    def test_new_nested_grant_and_other_project(self):
        items = self.selected()
        with self.assertRaises(Reject):
            batch.commit(self.store.root, self.second, self.get(self.second), self.index, items)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Lab", self.folder, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.add(items)
        self.assertEqual(self.get(self.grant), self.before)

    def test_old_grant(self):
        items = self.selected()
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.add(items)

    def test_write_failure_and_draft_changed(self):
        items = self.selected()
        with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("locked")):
            with self.assertRaises(sqlite3.OperationalError):
                self.add(items)
        self.assertEqual(self.get(self.grant), self.before)
        other = workbench.draft(self.store, self.grant, None, dict(self.before, content="other"))
        with self.assertRaises(Reject):
            self.add(items)
        self.assertEqual(self.get(self.grant), other)

    def test_changed_after_add_blocks_send(self):
        row = self.add(self.selected())
        (self.root / self.names[0]).write_text("changed")
        with self.assertRaises(Reject):
            desktop_ops.request(self.store, dict(action="compose", mode="start", projectID=self.grant,
                text=row["content"], taskMode="chat", files=row["files"], operationID=row["operationID"],
                draftRevision=row["revision"]))
        self.assertEqual(self.get(self.grant), row)
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_ordinary_history_and_temp_excluded(self):
        w = NS(task=None, project=self.grant, edit=self.before, closed=False, temp=None,
               goals=NS(creating=False), state=dict(projects=[dict(id=self.grant, files=True)]))
        self.assertTrue(batch.allowed(w, self.grant))
        self.assertFalse(batch.allowed(w, None))
        self.assertFalse(batch.allowed(w, self.second))
        w.temp = object()
        self.assertFalse(batch.allowed(w, self.grant))
        w.temp = None
        w.task = uid()
        self.assertFalse(batch.allowed(w, self.grant))


if __name__ == "__main__":
    unittest.main()
