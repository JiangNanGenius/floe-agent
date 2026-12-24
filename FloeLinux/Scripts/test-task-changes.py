#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic committed writes on the existing local task fixture."""

import runpy
import unittest
from pathlib import Path
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-task-inspector.py")))
import task_inspector as panel
from continuation import file_stamp
from store import Reject, uid, digest
from desktop_ops import binding


class Changes(unittest.TestCase):
    fixture = base["Progress"]
    native = fixture.native
    prepare = fixture.prepare
    row = fixture.row
    mutate = fixture.mutate
    context = fixture.context
    window = fixture.window

    def setUp(self):
        self.fixture.setUp(self)
        self.fixture.move_to_project(self)
        self.path = self.base / "project" / "work.txt"
        self.path.write_text("支架 42")
        self.mutate(self.key, taskMode="agent")
        self.stamp()

    def stamp(self):
        with self.store.tx() as db:
            record = file_stamp(binding(self.store, db, self.grant), self.path.name)
        self.created = dict(path=self.path.name, approval=uid(), after=record["digest"], stamp=record)
        self.mutate(self.key, created=[self.created])

    def select(self):
        return panel.changes_for(self.root, self.owner)[0][0]

    def preview(self, entry):
        return panel.changes_for(self.root, self.owner, entry)[1]

    def test_committed_only(self):
        self.mutate(
            self.key,
            created=[],
            inFlight=self.created,
            uncertain=[self.created],
            activities=[dict(state="completed", toolName="files.create", path=self.path.name)],
        )
        self.assertFalse(panel.available(self.root, self.owner))
        self.mutate(self.key, edits=[dict(self.created, before=digest(b"old"))])
        entry = self.select()
        self.assertEqual(entry.kind, "edits")
        self.assertEqual(self.preview(entry), ("match", "支架 42"))
        self.mutate(self.key, edits=[], created=[self.created])
        with self.assertRaises(Reject):
            self.preview(entry)

    def test_changed_missing_and_replaced(self):
        entry = self.select()
        self.path.rename(self.base / "old")
        self.assertEqual(self.preview(entry), ("missing", None))
        self.path.write_text("支架 42")
        self.assertEqual(self.preview(entry), ("changed", None))
        self.path.write_text("new content")
        self.assertEqual(self.preview(entry), ("changed", None))
        self.path.unlink()
        self.path.symlink_to(self.base / "old")
        self.assertEqual(self.preview(entry), ("denied", None))

    def test_no_version_or_untrusted_content(self):
        self.mutate(self.key, created=[dict(self.created, stamp=None)])
        self.assertEqual(self.preview(self.select()), ("unknown", None))
        for s in ["password=sample", "<html>error", "x" * 32769]:
            self.path.write_text(s)
            if len(s) > 32768:
                # A later oversized replacement cannot render as the original.
                self.assertEqual(self.preview(self.select()), ("changed", None))
            else:
                self.stamp()
                self.assertEqual(self.preview(self.select()), ("hidden", None))

    def test_no_untrusted_paths(self):
        for name in ("../work.txt", "/tmp/other", "x/.env", "hidden\\path", "token.txt", "x\nfile"):
            self.mutate(self.key, created=[dict(self.created, path=name)])
            self.assertFalse(panel.available(self.root, self.owner))

    def test_no_other_scope(self):
        entry = self.select()
        before = self.store.path.read_bytes()
        for p in [self.second, None]:
            with self.assertRaises(Reject):
                panel.changes_for(self.root, (p, *self.owner[1:]), entry)
        for i in [1, 2, 3]:
            key = list(self.owner)
            key[i] = uid()
            self.assertFalse(panel.available(self.root, tuple(key)))
        self.assertEqual(before, self.store.path.read_bytes())
        self.path.parent.rename(self.base / "old")
        self.path.parent.mkdir()
        self.path.write_text("private")
        self.assertFalse(panel.available(self.root, self.owner))

    def test_excluded_subproject_and_unknown_owner(self):
        folder = self.path.parent / "nested"
        folder.mkdir()
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Lab", folder, True, False, workbench=True)
        self.mutate(self.key, created=[dict(self.created, path="nested/work.txt")])
        self.assertFalse(panel.available(self.root, self.owner))
        self.mutate(self.key, created=[self.created], webOrigin={"revision": uid()})
        self.assertFalse(panel.available(self.root, self.owner))

    def queued(self):
        p = panel.Inspector.__new__(panel.Inspector)
        p.w = self.window()
        p.ui = Mock()
        p.bound = self.owner
        p.changes = True
        p.data = p.menu = p.request = p.selected = None
        p.scroll = p.rows = p.newer = p.older = Mock()
        p.load_changes(self.select())
        read, finish = p.w.async_call.call_args.args
        return p, read(), finish

    def test_revoked_before_delivery(self):
        p, data, finish = self.queued()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        finish(data)
        p.w.close_inspector.assert_called_once()
        self.assertIsNone(p.data)

    def test_replaced_before_delivery(self):
        p, data, finish = self.queued()
        self.path.write_text("not this version")
        finish(data)
        self.assertEqual(p.data[1], ("changed", None))

    def test_late_after_switch_or_close(self):
        p, data, finish = self.queued()
        p.w.generation += 1
        finish(data)
        p.w.close_inspector.assert_called_once()
        self.assertIsNone(p.data)
        p, data, finish = self.queued()
        p.reset()
        finish(data)
        self.assertIsNone(p.data)


if __name__ == "__main__":
    unittest.main()
