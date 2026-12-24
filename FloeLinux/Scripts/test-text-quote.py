#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Quote from a native text preview. Synthetic drafts and projects only."""

from pathlib import Path
import runpy
import sqlite3
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-office-quote.py")))
import local_reading as local
import workbench
from store import Reject, Store, uid


class TextQuote(unittest.TestCase):
    get = base["Quote"].get
    native = base["Quote"].native
    create = base["Quote"].create
    row = base["Quote"].row
    save = base["Quote"].save

    def setUp(self):
        base["base"]["Drafts"].setUp(self)
        self.name = "docs/摘录.md"
        self.path = self.root / self.name
        self.path.parent.mkdir()
        self.value = "不选𠮷首行\r\n  两格缩进\r\n\r\n末尾不选"
        self.path.write_bytes(self.value.encode("utf-8-sig"))
        self.snap = local.read_document(self.store.root, self.grant, self.name, lambda: True)
        self.span = (2, len(self.value)-2)
        self.saved = self.save("保留原始文字")

    def quote(self, span, **overrides):
        args = dict(project=self.grant, task=None, run=None, path=self.name, snapshot=self.snap, saved=self.saved)
        return local.append_quote(self.store.root, span=span, **dict(args, **overrides))

    def test_unicode_selection_and_reopen(self):
        after = self.quote(self.span)
        self.assertEqual(after["content"], "保留原始文字\n\n摘录.md\n\n> 𠮷首行\n>   两格缩进\n> \n> 末尾")
        for key in ("taskMode", "files", "cursor", "anchor"):
            self.assertEqual(after[key], self.saved[key])
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, None), after)
        self.assertEqual(self.get(self.second)["files"], [])
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())
        with self.assertRaises(Reject):
            self.quote(self.span)

    def test_entire_task_and_wrong_run(self):
        task = self.create(self.grant)
        row = workbench.draft(self.store, self.grant, task["id"])
        full = (0, len(self.value))
        with self.assertRaises(Reject):
            self.quote(full, saved=row, task=task["id"], run=uid())
        after = self.quote(full, saved=row, task=task["id"], run=task["run"])
        self.assertEqual(after["content"], "摘录.md\n\n> 不选𠮷首行\n>   两格缩进\n> \n> 末尾不选")
        self.assertEqual(after["cursor"], len(after["content"]))
        self.assertEqual(self.get(self.grant), self.saved)

    def test_no_expansion_or_confusion(self):
        for span in [(0, 0), (-1, 1), (0, 500), (4, 1), (5, 7), None]:
            with self.assertRaises(Reject):
                self.quote(span)
        for key, val in (("truncated", True), ("text", "password: sample\n安全内容")):
            with self.assertRaises(Reject):
                self.quote((0, 2), snapshot=dict(self.snap, view=dict(self.snap["view"], **{key: val})))
        self.assertEqual(self.get(self.grant), self.saved)

    def test_limits_and_lines(self):
        view = dict(kind="text", truncated=False, text="一\r\n二\r三\n")
        self.assertEqual(local.text_quote(self.name, view, (0, 7)), "摘录.md\n\n> 一\n> 二\n> 三\n> ")
        with self.assertRaises(Reject):
            local.text_quote("a/b\nc.txt", view, (0, 1))
        self.saved = self.save("中"*5460)
        with self.assertRaises(Reject):
            self.quote(self.span)
        self.assertEqual(self.get(self.grant), self.saved)

    def test_project_and_file(self):
        for project in (self.second, None):
            with self.assertRaises(Reject):
                self.quote(self.span, project=project)
        self.path.write_bytes(self.path.read_bytes())
        with self.assertRaises(Reject):
            self.quote(self.span)
        self.assertEqual(self.get(self.grant), self.saved)

    def test_rollback_and_conflict(self):
        with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("busy")):
            with self.assertRaises(sqlite3.OperationalError):
                self.quote(self.span)
        self.assertEqual(self.get(self.grant), self.saved)
        latest = self.save("新的文字保留")
        with self.assertRaises(Reject):
            self.quote(self.span)
        self.assertEqual(self.get(self.grant), latest)

    def test_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.quote(self.span)


if __name__ == "__main__":
    unittest.main()
