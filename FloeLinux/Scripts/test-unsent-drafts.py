#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Home composer recovery with a real, isolated SQLite store."""

from pathlib import Path
import runpy
import sqlite3
import time
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
import unsent_drafts as drafts
import desktop_ops
import workbench as wb
from store import Store, Reject, uid


class Drafts(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        (self.other / "read.txt").write_text("separate")
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=1 WHERE grantID=?", (self.second,))
            self.first_file = desktop_ops.read_attachment(
                desktop_ops.binding(self.store, db, self.grant), "read.txt"
            )[0]
            self.second_file = desktop_ops.read_attachment(
                desktop_ops.binding(self.store, db, self.second), "read.txt"
            )[0]

    def get(self, scope=None):
        return wb.draft(self.store, scope, None)

    def keys(self, scope=None, offset=0):
        return drafts.dates(self.store.root, scope, offset)

    def test_swap_selection_and_operation(self):
        first = dict(self.home, content="头🧊\n尾", taskMode="plan", cursor=1, anchor=4)
        blank = drafts.exchange(self.store, None, first, None, default="chat")
        self.assertEqual((blank["content"], blank["taskMode"]), ("", "chat"))
        (key,) = self.keys()
        self.store = Store(self.store.root)
        second = dict(self.get(), content="Second", cursor=3)
        recovered = drafts.exchange(self.store, None, second, None, key)
        for field in drafts.FIELDS:
            self.assertEqual(recovered[field], first[field])
        self.assertNotEqual(recovered["operationID"], first["operationID"])
        self.assertEqual(self.get(), recovered)
        self.assertNotIn(key, self.keys())
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, recovered, None, key)
        again = drafts.exchange(self.store, None, recovered, None, self.keys()[0])
        self.assertEqual(again["content"], "Second")
        self.assertEqual(len(self.keys()), 1)

    def test_same_second_and_pages(self):
        with patch.object(drafts.time, "time_ns", return_value=1800000000000000000):
            for i in range(12):
                drafts.exchange(self.store, None, dict(self.get(), content=f"private {i}"), None)
        keys = self.keys()[: drafts.PAGE] + self.keys(offset=drafts.PAGE)
        self.assertEqual(len(set(keys)), 12)
        labels = list(drafts.captions(keys, 0))
        self.assertEqual(len(set(labels)), 12)
        self.assertNotIn("private", str(labels))
        self.assertEqual(len({s.split("·")[1] for s in labels}), 1)
        for i, k in enumerate(keys):
            self.assertEqual(
                drafts.exchange(self.store, None, self.get(), None, k)["content"], f"private {11 - i}"
            )

    def test_scopes_legacy_and_files(self):
        a, b = self.grant, self.second
        with self.store.tx() as db:
            wb._put(db, a, "", dict(content="legacy", cursor=0, anchor=0, files=[]))
        wb.draft(self.store, b, None, dict(self.get(b), files=[self.second_file]))
        src = dict(self.get(a), files=[self.first_file], taskMode="chat")
        target = drafts.exchange(self.store, a, src, b)
        self.assertEqual(target["files"], [self.second_file])
        self.assertFalse(target["content"])
        self.assertEqual(self.keys(b) + self.keys(), [])
        (key,) = self.keys(a)
        for scope in (None, b):
            with self.assertRaises(Reject):
                drafts.exchange(self.store, scope, self.get(scope), scope, key)
        self.assertEqual(self.get(a)["files"], [])
        result = drafts.exchange(self.store, a, self.get(a), a, key)
        self.assertEqual(result["legacy"], src["legacy"])
        self.assertEqual(result["files"], [self.first_file])
        self.assertEqual(result["taskMode"], "chat")
        self.assertEqual(self.get(b)["files"], [self.second_file])
        self.assertEqual(self.get()["content"], src["content"])
        self.assertEqual(self.keys(a), [])

    def test_files_only_changed_and_replaced(self):
        a = self.grant
        src = dict(self.get(a), content="", anchor=0, cursor=0, files=[self.first_file])
        blank = drafts.exchange(self.store, a, src, a)
        (key,) = self.keys(a)
        path = self.root / "read.txt"
        path.rename(self.root / "original.txt")
        path.write_text("local text")
        for _ in range(2):
            with self.assertRaises((Reject, OSError)):
                drafts.exchange(self.store, a, blank, a, key)
            self.assertEqual(self.get(a), blank)
            self.assertEqual(self.keys(a), [key])
            path.unlink()
            path.symlink_to("original.txt")

    def test_grant_replacement_and_root(self):
        a = self.grant
        blank = drafts.exchange(self.store, a, self.get(a), a)
        (key,) = self.keys(a)
        old = self.base / "old"
        self.root.rename(old)
        self.root.mkdir()
        with self.assertRaises(Reject):
            self.keys(a)
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, blank, a, key)
        with self.store.tx() as db:
            fresh = self.store.grant(
                db, "workbench", self.project, "Lab", self.root, True, False, workbench=True
            )
            self.assertFalse(db.execute("SELECT 1 FROM desktop_drafts WHERE grantID=?", (a,)).fetchone())
        self.assertNotEqual(a, fresh)
        self.assertEqual(self.keys(fresh), [])
        with self.assertRaises(Reject):
            drafts.exchange(self.store, fresh, self.get(fresh), fresh, key)

    def test_bad_target_and_conflicting_writer(self):
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, self.home, uid())
        self.assertEqual(self.get(), self.home)
        self.assertEqual(self.keys(), [])
        blank = drafts.exchange(self.store, None, self.home, None)
        stale = self.keys()[0]
        updated = wb.draft(self.store, None, None, dict(blank, content="newer"))
        for chosen in (stale, None):
            with self.assertRaises(Reject):
                drafts.exchange(self.store, None, dict(blank, content="late"), None, chosen)
        self.assertEqual(self.get(), updated)
        self.assertEqual(self.keys(), [stale])

    def test_transaction_failure(self):
        blank = drafts.exchange(self.store, None, self.home, None)
        key = self.keys()[0]
        current = wb.draft(self.store, None, None, dict(blank, content="keep me"))
        with self.store.tx() as db:
            db.execute(
                "CREATE TRIGGER refuse BEFORE INSERT ON desktop_drafts WHEN new.task='' "
                "BEGIN SELECT RAISE(ABORT,'fail'); END"
            )
        with self.assertRaises(sqlite3.IntegrityError):
            drafts.exchange(self.store, None, current, None, key)
        self.assertEqual(self.keys(), [key])
        self.assertEqual(self.get(), current)
        with self.store.tx():
            start = time.monotonic()
            with self.assertRaises(sqlite3.OperationalError):
                drafts.exchange(self.store, None, current, None, key)
            self.assertLess(time.monotonic() - start, 0.5)

    def test_corrupt_or_foreign(self):
        blank = drafts.exchange(self.store, None, self.home, None)
        key = self.keys()[0]
        with self.store.tx() as db:
            db.execute("UPDATE desktop_drafts SET body=? WHERE task=?", (b"{}", key))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, blank, None, key)
        self.assertEqual(self.get(), blank)
        self.assertEqual(self.keys(), [key])
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, dict(blank, content="new"), None, "@files")
        with self.assertRaises(Reject):
            drafts.exchange(self.store, self.grant, self.home, self.grant)

    def test_explicit_new_only(self):
        w = NS(
            state={"ordinaryTasks": True},
            closed=False,
            busy=False,
            composing=False,
            scope_available=lambda *_: True,
            project=None,
            task=None,
            page="task",
            edit=self.home,
            temp=None,
            compact_detail=False,
            goals=NS(creating=False),
            contents=lambda: "draft",
            input=Mock(),
            files=[],
            select=Mock(),
        )
        ui = Mock()
        ui.gtk.Window.list_toplevels.return_value = []
        c = drafts.Recovery(w, ui)
        c.commit = Mock()
        for name, value in (("edit", None), ("busy", True), ("composing", True), ("closed", True)):
            with patch.object(w, name, value):
                c.new()
        w.select.assert_not_called()
        for name, value in (
            ("page", "center"),
            ("page", "files"),
            ("task", uid()),
            ("temp", True),
            ("compact_detail", True),
        ):
            with patch.object(w, name, value):
                c.new()
        self.assertEqual(w.select.call_count, 5)
        c.commit.assert_not_called()
        c.new(self.grant)
        c.commit.assert_called_once_with(self.grant)
        w.project = self.grant
        w.edit = self.get(self.grant)
        c.new()
        c.commit.assert_called_with(None)
        c.commit.reset_mock()
        w.scope_available = lambda state, project: project is not None
        c.new()
        c.commit.assert_not_called()
        w.select.assert_called_with(None)

    def test_project_to_personal(self):
        a = self.grant
        src = dict(self.get(a), files=[self.first_file])
        result = drafts.exchange(self.store, a, src, None)
        self.assertIsNone(result["project"])
        self.assertFalse(result["content"] or result["files"] or self.keys())
        self.assertEqual(len(self.keys(a)), 1)
        recovered = drafts.exchange(self.store, a, self.get(a), a, self.keys(a)[0])
        self.assertEqual(recovered["files"], src["files"])
        self.assertEqual(recovered["content"], src["content"])


if __name__ == "__main__":
    unittest.main()
