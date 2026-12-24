#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Same-directory local duplicates without overwriting or following stale previews."""
from pathlib import Path
import os
import runpy
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-office-quote.py")))
import local_reading as local
import workbench
from store import Reject


class Duplicate(unittest.TestCase):
    get = base["Quote"].get
    save = base["Quote"].save
    setUp = base["Quote"].setUp

    def duplicate(self, suffix="副本", active=lambda: True):
        return local.duplicate_document(self.store.root, self.grant, self.name, self.snapshot, suffix, active)

    def test_unchanged_office_source_draft_and_number(self):
        before = self.path.read_bytes()
        for suffix, tail in (("副本", "副本"), ("副本", "副本 2"), ("copy", "copy")):
            result = self.duplicate(suffix)
            self.assertEqual(result, f"docs/清单 {tail}.docx")
            copy = self.root / result
            self.assertFalse(copy.samefile(self.path))
            self.assertFalse(copy.stat().st_mode & 0o077)
            self.assertEqual(copy.read_bytes(), before)
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(workbench.draft(self.store, self.grant, None), self.saved)
        with self.store.tx() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 0)

    def test_text_preserves_encoding(self):
        for name, data in (("plain", b""), ("plan.v1.txt", b"\xef\xbb\xbfhi\r\n")):
            (self.root / name).write_bytes(data)
            snap = local.read_document(self.store.root, self.grant, name, lambda: True)
            result = local.duplicate_document(self.store.root, self.grant, name, snap, "copy", lambda: True)
            self.assertEqual((self.root / result).read_bytes(), data)
            self.assertIn(result, ("plain copy", "plan.v1 copy.txt"))

    def test_skip_occupied_files_directories_and_links(self):
        occupied = self.path.with_name("清单 副本.docx")
        occupied.write_bytes(b"keep")
        self.path.with_name("清单 副本 2.docx").symlink_to(occupied)
        self.path.with_name("清单 副本 3.docx").mkdir()
        self.assertEqual(self.duplicate(), "docs/清单 副本 4.docx")
        self.assertEqual(occupied.read_bytes(), b"keep")

    def test_name_outside_directory_rejected(self):
        for value in ("../x", "/tmp", "copy/other"):
            with self.assertRaises(Reject):
                self.duplicate(value)

    def test_swapped_source(self):
        self.path.rename(self.path.with_name("moved.docx"))
        self.path.write_bytes(self.snapshot["data"])
        with self.assertRaises(Reject):
            self.duplicate()
        self.assertFalse((self.root / "docs/清单 副本.docx").exists())

    def test_recheck_directly_before_link(self):
        def changed():
            if list(self.path.parent.glob(".floe-copy-*")):
                self.path.write_bytes(b"changed")
            return True
        with self.assertRaises(Reject):
            self.duplicate(active=changed)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_late_cancel_and_failure_leave_no_stage(self):
        with self.assertRaises(Reject):
            self.duplicate(active=lambda: not list(self.path.parent.glob(".floe-copy-*")))
        with patch.object(os, "fsync", side_effect=OSError):
            with self.assertRaises(OSError):
                self.duplicate()
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_revoke_and_wrong_project(self):
        with self.assertRaises((Reject, OSError)):
            local.duplicate_document(self.store.root, self.second, self.name, self.snapshot, "copy", lambda: True)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.duplicate()
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_target_appears_at_commit(self):
        old = os.link
        def collide(src, dst, **opts):
            if dst == "清单 副本.docx":
                self.path.with_name(dst).write_bytes(b"racing")
            return old(src, dst, **opts)
        with patch.object(os, "link", collide):
            self.assertEqual(self.duplicate(), "docs/清单 副本 2.docx")
        self.assertEqual(self.path.with_name("清单 副本.docx").read_bytes(), b"racing")


if __name__ == "__main__":
    unittest.main()
