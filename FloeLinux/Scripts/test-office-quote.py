#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Office visible fields to an exact local composer, with no provider or private fixture."""

from pathlib import Path
import os
import runpy
import sqlite3
import unittest
from unittest.mock import patch
from zipfile import ZipFile

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import document_preview as docs
import local_reading as local
import workbench
from store import Store, Reject, uid


def document(path):
    with ZipFile(path, "w") as doc:
        doc.writestr("[Content_Types].xml",
                     f'<Types xmlns="{docs.CT[1:-1]}"><Override PartName="/word/document.xml" '
                     f'ContentType="{docs.MIME}{docs.MAIN["docx"][1]}"/></Types>')
        doc.writestr("_rels/.rels",
                     f'<Relationships xmlns="{docs.OPC[1:-1]}"><Relationship Id="one" '
                     f'Type="{docs.REL}/officeDocument" Target="word/document.xml"/></Relationships>')
        doc.writestr("word/document.xml",
                     f'<w:document xmlns:w="{docs.W[1:-1]}"><w:body>'
                     '<w:p><w:r><w:t>报价单</w:t></w:r></w:p>'
                     '<w:p><w:r><w:rPr><w:vanish/></w:rPr><w:t>HIDDEN</w:t></w:r></w:p>'
                     '<w:p><w:r><w:t>周五</w:t></w:r></w:p></w:body></w:document>')


class Quote(unittest.TestCase):
    get = base["Drafts"].get
    native = base["base"]["Move"].native
    create = base["base"]["Move"].create
    row = base["base"]["Move"].row

    def setUp(self):
        base["Drafts"].setUp(self)
        self.name = "docs/清单.docx"
        self.path = self.root / self.name
        self.path.parent.mkdir()
        document(self.path)
        self.snapshot = local.read_document(self.store.root, self.grant, self.name, lambda: True)
        self.saved = self.save("保留原始文字")

    def save(self, content):
        return workbench.draft(self.store, self.grant, None, dict(
            self.get(self.grant), content=content, cursor=4, anchor=1, taskMode="chat",
            operationID=uid(), files=[self.first_file]))

    def insert(self):
        return local.append_office(self.store.root, self.grant, None, None, self.name, self.snapshot, self.saved)

    def test_visible_and_isolated(self):
        self.assertTrue(local.matches_preview(self.store.root, self.grant, self.name, self.snapshot["stamp"]))
        after = self.insert()
        self.assertEqual(after["content"], "保留原始文字\n\n清单.docx\n\n> 报价单\n> 周五")
        for k in ("taskMode", "cursor", "anchor", "files"):
            self.assertEqual(after[k], self.saved[k])
        self.assertEqual(self.get(self.second)["files"], [])
        self.assertNotEqual(self.saved["operationID"], after["operationID"])
        self.assertEqual(workbench.draft(Store(self.store.root), self.grant, None), after)
        with self.assertRaises(Reject):
            self.insert()
        with self.store.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_existing_and_wrong_run(self):
        task = self.create(self.grant)
        row = workbench.draft(self.store, self.grant, task["id"])
        with self.assertRaises(Reject):
            local.append_office(self.store.root, self.grant, task["id"], uid(), self.name, self.snapshot, row)
        after = local.append_office(self.store.root, self.grant, task["id"], task["run"],
                                    self.name, self.snapshot, row)
        self.assertEqual(after["content"], "清单.docx\n\n> 报价单\n> 周五")
        self.assertEqual(after["cursor"], len(after["content"]))
        self.assertEqual(self.saved, self.get(self.grant))

    def test_multiline_and_placeholders(self):
        for kind in docs.MAIN:
            view = dict(kind=kind, truncated=False, fields=[dict(label="not body", text="一\r\n二\n\n三")])
            name = "项目." + kind
            self.assertEqual(local.office_quote(name, view), name + "\n\n> 一\n> 二\n> \n> 三")

    def test_empty_sensitive_and_truncated(self):
        for value in ("  ", "<html>error", "password: sample", "⟨credential:masked⟩"):
            with self.assertRaises(Reject):
                local.office_quote(self.name, dict(kind="docx", truncated=False, fields=[dict(text=value)]))
        self.snapshot["view"]["truncated"] = True
        with self.assertRaises(Reject):
            self.insert()
        self.assertEqual(self.get(self.grant), self.saved)

    def test_size(self):
        self.saved = self.save("中"*5460)
        with self.assertRaises(Reject):
            self.insert()
        self.assertEqual(self.get(self.grant), self.saved)

    def test_file_replaced(self):
        st = self.path.stat()
        self.path.write_bytes(b"x"*st.st_size)
        os.utime(self.path, ns=(st.st_atime_ns, st.st_mtime_ns))
        self.assertFalse(local.matches_preview(self.store.root, self.grant, self.name, self.snapshot["stamp"]))
        with self.assertRaises(Reject):
            self.insert()
        self.assertEqual(self.get(self.grant), self.saved)

    def test_same_name_other_project(self):
        with self.assertRaises(Reject):
            local.append_office(self.store.root, self.second, None, None, self.name, self.snapshot, self.saved)
        self.assertEqual(self.get(self.grant), self.saved)

    def test_newer_draft_wins(self):
        latest = self.save("后写入的文字")
        with self.assertRaises(Reject):
            self.insert()
        self.assertEqual(self.get(self.grant), latest)

    def test_regrant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.insert()

    def test_write_failure(self):
        with patch.object(workbench, "_put", side_effect=sqlite3.OperationalError("busy")):
            with self.assertRaises(sqlite3.OperationalError):
                self.insert()
        self.assertEqual(self.get(self.grant), self.saved)


if __name__ == "__main__":
    unittest.main()
