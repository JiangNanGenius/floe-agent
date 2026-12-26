#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Isolated desktop grants and real files only; no UI, service, trash or network."""

import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

if __name__ == "__main__" and len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
    linux = Path(sys.argv.pop(1)).resolve()
else:
    linux = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(linux / "Device"), str(linux / "Desktop")]

import desktop_ops
import workbench
import unsent_drafts
import local_reading
import workspace_transfer as transfer
from store import Reject, Store, uid


class Project(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.home / "state"
        self.store = Store(self.root, init=True)
        self.project = uid()
        self.folder = self.home / "A"
        self.docs = self.folder / "docs"
        self.out = self.folder / "out"
        self.docs.mkdir(parents=True)
        self.out.mkdir()
        self.note = self.docs / "记录.txt"
        self.path = "docs/记录.txt"
        self.body = "Synthetic A · B".encode()
        self.note.write_bytes(self.body)
        self.note.chmod(0o640)
        with self.store.tx() as db:
            self.store.update(db, executor=True)
            self.grant = self.store.grant(db, "workbench", self.project, "A", self.folder, True, False, workbench=True)
        self.preview = self.read()

    def read(self):
        return local_reading.read_document(self.root, self.grant, self.path, lambda: True)

    def move(self, to="out/new.txt", keep=False, live=lambda: True):
        return transfer.move(self.root, self.grant, self.path, self.preview, to, keep, live)

    def denied(self, *args, **kwargs):
        with self.assertRaises((OSError, Reject, ValueError)):
            self.move(*args, **kwargs)


class Boundaries(Project):
    def test_escape_and_invalid_paths(self):
        for target in ("", self.path, "out//a.txt", "/new.txt", "../new.txt", "out/../x",
                       ".git/config", "not-there/n.txt", "out/key.pem", "secret.txt", "out/",
                       "out/ new.txt", "out/bad\\name", "out/\0.txt", "out/x:y", "out/" + "a"*1100):
            self.denied(target)
        self.denied(keep="true")
        self.assertEqual(self.note.read_bytes(), self.body)
        self.assertEqual(list(self.out.iterdir()), [])

    def test_not_the_original_preview(self):
        self.preview["data"] = b"changed"
        self.denied()
        self.preview = self.read()
        self.preview["stamp"] = (*self.preview["stamp"][:2], "0"*64)
        self.denied()
        self.preview = self.read()
        self.note.write_bytes(b"!" * len(self.body))
        self.denied()
        self.preview = self.read()
        self.note.rename(self.docs / "prior")
        self.note.write_bytes(b"!" * len(self.body))
        self.denied()
        self.assertFalse((self.out / "new.txt").exists())

    def test_revoked_and_regranted(self):
        with self.store.tx() as db:
            db.execute("DELETE FROM grants")
        self.denied()
        with self.store.tx() as db:
            fresh = self.store.grant(db, "workbench", self.project, "A", self.folder, True, False, workbench=True)
        self.assertNotEqual(fresh, self.grant)
        self.denied()
        self.assertEqual(self.note.read_bytes(), self.body)

    def test_denied_grant_and_excluded_subproject(self):
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0")
        self.denied()
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=1")
            self.store.grant(db, "workbench", uid(), "nested", self.out, True, False, workbench=True)
        self.denied()
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "inner", self.docs, True, False, workbench=True)
        self.denied("top.txt")
        self.assertTrue(self.note.exists())

    def test_links_and_nonregular(self):
        self.out.rmdir()
        self.out.symlink_to(self.home)
        self.denied()
        self.assertFalse((self.home / "new.txt").exists())
        self.out.unlink()
        self.out.mkdir()
        elsewhere = self.home / "other"
        os.link(self.note, elsewhere)
        self.denied()
        self.note.unlink()
        self.note.symlink_to(elsewhere)
        self.denied()
        self.note.unlink()
        self.note.mkdir()
        self.denied()
        self.note.rmdir()
        os.mkfifo(self.note)
        self.denied()
        self.assertEqual(elsewhere.read_bytes(), self.body)

    def test_changed_root_and_parent(self):
        self.docs.rename(self.folder / "original")
        self.docs.mkdir()
        (self.folder / "original" / self.note.name).rename(self.note)
        self.denied()
        self.preview = self.read()
        self.folder.rename(self.home / "old")
        self.folder.mkdir()
        self.denied()
        self.assertTrue((self.home / "old" / self.path).exists())

    def test_read_only_source(self):
        self.note.chmod(0o440)
        self.preview = self.read()
        self.denied()
        self.assertTrue(self.note.exists())

    def test_cancellation_and_rebinding_before_commit(self):
        # A spy at the syscall boundary must not run for any of these.
        with patch.object(transfer, "_exclusive") as factory:
            self.denied(live=lambda: False)
            self.denied(live=iter([True, False]).__next__)
            self.denied(live=iter([True, True, False]).__next__)

            def switch():
                yield True
                yield True
                self.out.rename(self.folder / "previous")
                self.out.mkdir()
                yield True

            self.denied(live=switch().__next__)

            def swap_source():
                yield True
                yield True
                self.note.rename(self.docs / "prior")
                self.note.write_bytes(self.body)
                yield True

            self.denied(live=swap_source().__next__)
            factory.return_value.assert_not_called()
        self.assertTrue(self.note.exists())

    def test_unavailable_preserves_original(self):
        with patch.object(transfer, "_exclusive", side_effect=Reject("unavailable")):
            self.assertRaisesRegex(Reject, "unavailable", self.move)
        if sys.platform != "linux":
            self.assertRaisesRegex(Reject, "unavailable", self.move)
        self.assertEqual(self.note.read_bytes(), self.body)
        self.assertFalse((self.out / "new.txt").exists())


class DraftProtection(Project):
    def setUp(self):
        super().setUp()
        with self.store.tx() as db:
            grant = desktop_ops.binding(self.store, db, self.grant)
            self.meta = desktop_ops.read_attachment(grant, self.path)[0]
        self.blank = workbench.draft(self.store, self.grant, None)
        self.pending = dict(self.blank, content="hello", anchor=1, cursor=3, files=[self.meta])

    def blocked(self):
        with patch.object(transfer, "_exclusive") as factory:
            for target in ("docs/renamed.txt", "out/new.txt"):
                for keep in (False, True):
                    self.assertRaisesRegex(Reject, "inDraft", self.move, target, keep)
            factory.assert_not_called()
        self.assertEqual(self.note.read_bytes(), self.body)

    def test_active_then_removed(self):
        before = workbench.draft(self.store, self.grant, None, self.pending)
        self.blocked()
        self.assertEqual(before, workbench.draft(self.store, self.grant, None))
        workbench.draft(self.store, self.grant, None, dict(before, files=[]))
        self.reaches_commit()

    def test_hidden_unsent_then_restored(self):
        blank = unsent_drafts.exchange(self.store, self.grant, self.pending, self.grant)
        self.blocked()
        key, = unsent_drafts.dates(self.root, self.grant)
        restored = unsent_drafts.exchange(self.store, self.grant, blank, self.grant, key)
        self.assertEqual(restored["files"], [self.meta])
        self.blocked()

    def test_replacement_is_not_the_parked_file(self):
        unsent_drafts.exchange(self.store, self.grant, self.pending, self.grant)
        self.note.rename(self.docs / "original.txt")
        self.note.write_bytes(self.body)
        self.preview = self.read()
        self.assertNotEqual(self.preview["stamp"][1][:2], self.meta["version"][:2])
        self.reaches_commit()
        self.assertTrue(transfer.draft_uses([{"path": self.path}], self.path, self.preview["stamp"][1]))
        self.assertTrue(transfer.draft_uses([self.meta], "other", self.meta["version"]))

    def test_edited_same_inode_stays_protected(self):
        unsent_drafts.exchange(self.store, self.grant, self.pending, self.grant)
        self.body += b" changed"
        self.note.write_bytes(self.body)
        self.preview = self.read()
        self.blocked()

    def test_legacy(self):
        with self.store.tx() as db:
            workbench._put(db, self.grant, "", dict(content="old", files=[self.meta]))
        self.blocked()

    def test_another_project_same_name(self):
        other = self.home / "B"
        (other / "docs").mkdir(parents=True)
        (other / self.path).write_bytes(self.body)
        with self.store.tx() as db:
            grant_id = self.store.grant(db, "workbench", uid(), "A", other, True, False, workbench=True)
            meta, _ = desktop_ops.read_attachment(desktop_ops.binding(self.store, db, grant_id), self.path)
            workbench._put(db, grant_id, workbench.FILES, dict(files=[meta]))
        self.assertFalse(transfer.draft_uses([meta], None, self.meta["version"]))
        self.reaches_commit()

    def test_second_grant_same_root(self):
        with self.store.tx() as db:
            same = self.store.grant(db, "workbench", uid(), "Alias", self.folder, True, False, workbench=True)
            workbench._put(db, same, workbench.FILES, dict(files=[self.meta]))
        self.assertTrue(transfer.draft_uses([self.meta], None, self.meta["version"]))
        self.blocked()

    def reaches_commit(self):
        with patch.object(transfer, "_exclusive") as factory:
            factory.return_value.return_value = False
            self.assertRaisesRegex(Reject, "conflict", self.move)
            factory.return_value.assert_called_once()


class Native(Project):
    def test_move_new_file_at_parked_path(self):
        with self.store.tx() as db:
            grant = desktop_ops.binding(self.store, db, self.grant)
            meta = desktop_ops.read_attachment(grant, self.path)[0]
        draft = workbench.draft(self.store, self.grant, None)
        unsent_drafts.exchange(self.store, self.grant, dict(draft, files=[meta]), self.grant)
        self.note.rename(self.docs / "original.txt")
        self.note.write_bytes(b"replacement")
        self.preview = self.read()
        self.move()
        self.assertEqual((self.out / "new.txt").read_bytes(), b"replacement")
        self.assertEqual((self.docs / "original.txt").read_bytes(), self.body)
        self.assertEqual(len(unsent_drafts.dates(self.root, self.grant)), 1)


    def test_rename_and_move(self):
        inode = self.note.stat().st_ino
        self.path = self.move("docs/renamed.txt")
        self.assertFalse(self.note.exists())
        self.assertEqual(self.path, "docs/renamed.txt")
        self.preview = self.read()
        new = self.move()
        dest = self.folder / new
        self.assertEqual(new, "out/new.txt")
        self.assertFalse((self.folder / self.path).exists())
        self.assertEqual((dest.stat().st_ino, stat.S_IMODE(dest.stat().st_mode), dest.read_bytes()),
                         (inode, 0o640, self.body))

    def test_conflicts(self):
        dest = self.out / "new.txt"
        dest.write_bytes(b"B")
        backup = self.out / "new (2).txt"
        backup.write_bytes(b"C")
        self.assertRaisesRegex(Reject, "conflict", self.move)
        self.assertTrue(self.note.exists())
        self.assertEqual(self.move(keep=True), "out/new (3).txt")
        self.assertEqual(dest.read_bytes(), b"B")
        self.assertEqual(backup.read_bytes(), b"C")
        self.assertEqual((self.out / "new (3).txt").read_bytes(), self.body)
        self.path = "out/new (3).txt"
        self.preview = self.read()
        self.assertEqual(self.move(keep=True), "out/new (4).txt")
        self.assertEqual((self.out / "new (4).txt").read_bytes(), self.body)

    def test_last_instant_collision(self):
        atomic = transfer._exclusive()
        dest = self.out / "new.txt"

        def race(*args):
            dest.write_bytes(b"arrived")
            return atomic(*args)

        with patch.object(transfer, "_exclusive", return_value=race):
            self.assertRaisesRegex(Reject, "conflict", self.move)
        self.assertEqual(dest.read_bytes(), b"arrived")
        self.assertEqual(self.note.read_bytes(), self.body)

    def test_symlink_and_directory_collision(self):
        dest = self.out / "new.txt"
        other = self.home / "other"
        other.write_bytes(b"C")
        dest.symlink_to(other)
        self.denied()
        self.assertTrue(dest.is_symlink())
        self.assertEqual(other.read_bytes(), b"C")
        dest.unlink()
        dest.mkdir()
        self.denied()
        self.assertTrue(dest.is_dir())
        self.assertTrue(self.note.exists())


if __name__ == "__main__":
    if sys.platform != "linux":
        Native = unittest.skip("requires Linux renameat2 and a supporting filesystem")(Native)
    unittest.main()
