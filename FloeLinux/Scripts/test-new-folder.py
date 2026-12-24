#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""The desktop can create an empty folder only in the directory the user saw."""

import os
from pathlib import Path
import runpy
import sqlite3
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import desktop_ops
import workspace_transfer as tx
from store import Reject
import workbench


class Folder(unittest.TestCase):
    def setUp(self):
        base["Drafts"].setUp(self)
        self.docs = self.root / "docs"
        self.docs.mkdir()
        self.stamp = tx.capture_folder(self.store.root, self.grant, "docs")

    def create(self, name="说明", folder="docs", stamp=None, active=lambda: True):
        return tx.create_folder(self.store.root, self.grant, folder,
                                stamp or self.stamp, name, active)

    def test_create_then_read_back(self):
        draft = workbench.draft(self.store, self.grant, None)
        before = workbench.draft(self.store, self.grant, None, dict(draft, files=[self.first_file]))
        home = workbench.draft(self.store, None, None)
        for folder in ("", "docs"):
            stamp = tx.capture_folder(self.store.root, self.grant, folder)
            result = self.create(folder=folder, stamp=stamp)
            dest = self.root / result
            self.assertEqual(dest, self.root / folder / "说明")
            self.assertTrue(dest.is_dir())
            self.assertFalse(dest.stat().st_mode & 0o077)
            reply = desktop_ops.request(self.store, dict(mode="files", folder=result, projectID=self.grant))
            self.assertEqual(reply["entries"], [])
            self.assertFalse((self.other / "说明").exists())
        self.assertEqual(workbench.draft(self.store, self.grant, None), before)
        self.assertEqual(workbench.draft(self.store, None, None), home)
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_names(self):
        for name in ("", "a/b", ".", "..", "../x", "x\\a", ".hidden", "passWord", "x.pem",
                     "a:", "x\0y", "a ", "\n", "a\u202eb", "中" * 86, None):
            with self.subTest(name=name), self.assertRaises(Reject):
                self.create(name)
        self.assertEqual(list(self.docs.iterdir()), [])

    def test_existing_file_folder_link(self):
        stamp = tx.capture_folder(self.store.root, self.grant, "")
        for existing in ("read.txt", "docs", "alias.txt"):
            with self.assertRaises(FileExistsError):
                self.create(existing, "", stamp)
        self.assertEqual((self.root / "read.txt").read_text(), "local text")
        self.assertTrue((self.root / "alias.txt").is_symlink())

    def test_replacement_at_last_check(self):
        def replace():
            self.docs.rename(self.root / "old")
            self.docs.mkdir()
            return True
        with self.assertRaises(Reject):
            self.create(active=self.mutate(replace))
        self.assertEqual(list(self.docs.iterdir()) + list((self.root / "old").iterdir()), [])

    @staticmethod
    def mutate(fn):
        first = True
        def current():
            nonlocal first
            if first:
                first = False
                return True
            return fn()
        return current

    def test_symlink_and_nested_grant(self):
        self.docs.rmdir()
        self.docs.symlink_to(self.other)
        with self.assertRaises((Reject, OSError)):
            self.create()
        self.assertFalse((self.other / "说明").exists())
        with self.assertRaises(Reject):
            tx.capture_folder(self.store.root, self.grant, "other")
        with self.assertRaises(Reject):
            self.create("other", "", tx.capture_folder(self.store.root, self.grant, ""))

    def test_revoke_and_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.create()
        self.assertFalse((self.docs / "说明").exists())

    def test_denied_and_busy(self):
        with self.store.tx() as db:
            with self.assertRaises(sqlite3.OperationalError):
                self.create()
            db.execute("UPDATE grants SET files=0 WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.create()
        self.assertEqual(list(self.docs.iterdir()), [])

    def test_other_grant_and_root(self):
        with self.assertRaises(Reject):
            tx.create_folder(self.store.root, self.second, "", self.stamp, "new", lambda: True)
        self.root.rename(self.base / "old")
        self.docs.mkdir(parents=True)
        with self.assertRaises(Reject):
            self.create()
        self.assertEqual(list(self.docs.iterdir()), [])

    def test_cancel_and_write_error(self):
        for state in ([False], [True, False]):
            with self.assertRaises(Reject):
                self.create(active=Mock(side_effect=state))
        with patch.object(os, "mkdir", side_effect=PermissionError):
            with self.assertRaises(PermissionError):
                self.create()
        self.assertEqual(list(self.docs.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
