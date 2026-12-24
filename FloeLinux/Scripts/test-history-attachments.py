#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Owner-only attachment previews across recent and paged turns."""

import runpy
import unittest
from io import BytesIO
from pathlib import Path
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-earlier.py")))
import history_attachment as preview
import local_reading as local
from files import read_file
from store import Reject, digest, uid


class History(unittest.TestCase):
    fixture = base["Earlier"]
    native = fixture.native
    row = fixture.row
    prepare = fixture.prepare
    context = fixture.context
    earlier = fixture.earlier
    mutate = fixture.mutate

    def setUp(self):
        self.fixture.setUp(self)
        self.fixture.to_project(self)
        self.head = (self.grant, self.key, self.info["run"], self.info["thread"], 11)
        self.folder = self.base / "project"
        self.path = self.folder / "read.txt"
        self.old = self.head[3]
        self.record(b"Archived text")
        self.args_read = (self.root, self.head, self.old, self.run_id, 0, self.meta, lambda: True)

    def record(self, data):
        self.path.write_bytes(data)
        with self.store.tx() as db:
            grant = local.binding(self.store, db, self.grant)
            content, version = read_file(grant, self.path.name, 32768, versioned=True)
        self.meta = dict(path=self.path.name, size=len(content), sha256=digest(content), version=version)
        self.mutate(self.old, attachments=[self.meta])
        self.run_id = self.native(action="compose", mode="read", task=self.old)["run"]

    def deny(self, *args):
        with self.assertRaises((Reject, OSError, ValueError)):
            preview.read(*(args or self.args_read))

    def test_recent_and_earlier(self):
        before = self.context()
        old = self.earlier(3, self.grant)[0][0]
        self.assertEqual(old["originals"], (self.run_id, [self.meta]))
        self.assertEqual(preview.read(*self.args_read), ("text", "Archived text"))
        self.assertNotIn("Archived text", str(old))
        self.mutate(self.recent[1], attachments=[self.meta])
        detail = self.native(action="compose", mode="read", task=self.key)
        self.assertNotIn("originals", str(detail))
        preview.recent(self.root, detail, None)
        self.assertEqual(detail["history"][1]["originals"][1], [self.meta])
        self.assertEqual(self.context(), before)
        self.assertNotIn("read.txt", str(self.context()))

    def test_direct_and_wrong_target(self):
        key = (self.grant, self.old, self.run_id, self.old, 9)
        self.assertEqual(preview.read(self.root, key, *self.args_read[2:])[1], "Archived text")
        for pos, wrong in [
            (1, (self.second, *self.head[1:])),
            (1, (*self.head[:2], uid(), *self.head[3:])),
            (2, self.recent[0]),
            (3, uid()),
            (4, 1),
            (6, lambda: False),
        ]:
            args = list(self.args_read)
            args[pos] = wrong
            self.deny(*args)

    def test_changed_after_load(self):
        self.assertEqual(preview.read(*self.args_read)[0], "text")
        self.path.rename(self.folder / "previous")
        self.path.write_bytes(b"Archived text")
        self.deny()
        with self.assertRaises(Reject):
            preview.verify(*self.args_read, chain=False)

    def test_missing_and_links(self):
        self.path.unlink()
        self.deny()
        self.path.symlink_to(self.other / "private.txt")
        self.deny()

    def test_no_version_no_guess(self):
        for wrong in (
            dict(path="read.txt"),
            dict(self.meta, path="../read.txt"),
            dict(self.meta, path=".env"),
            dict(self.meta, version=[]),
            dict(self.meta, sha256="0" * 64),
        ):
            self.mutate(self.old, attachments=[wrong])
            with patch.object(local, "attachment", wraps=local.attachment) as read:
                self.deny(*self.args_read[:5], wrong, self.args_read[-1])
                if not preview.complete(wrong):
                    read.assert_not_called()

    def test_revoke(self):
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.deny()

    def test_replaced_root(self):
        self.folder.rename(self.base / "original")
        self.folder.mkdir()
        self.path.write_bytes(b"Archived text")
        self.deny()

    def test_mismatched_chain(self):
        self.mutate(self.recent[0], previousTask=self.old)
        self.deny()

    def test_not_web(self):
        self.mutate(self.old, webOrigin={"revision": uid()})
        self.deny()

    def test_archived(self):
        with self.store.tx() as db:
            db.execute(
                "INSERT OR REPLACE INTO desktop_threads VALUES(?,?,?,?,?,?)",
                (self.grant, self.old, "Lab", 0, 1, uid()),
            )
        self.deny()

    def test_binary_or_unsafe(self):
        for data in [b"\0binary", b"Authorization: placeholder"]:
            self.record(data)
            self.deny(*self.args_read[:5], self.meta, self.args_read[-1])

    def test_verified_static_images(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Optional Pillow unavailable")
        for fmt in ("PNG", "JPEG"):
            data = BytesIO()
            Image.new("RGB", (20, 12), "blue").save(data, format=fmt)
            self.record(data.getvalue())
            kind, png = preview.read(*self.args_read[:5], self.meta, self.args_read[-1])
            self.assertEqual(kind, "image")
            with Image.open(BytesIO(png)) as image:
                self.assertEqual(image.size, (20, 12))
            self.record(data.getvalue()[:10])
            self.deny(*self.args_read[:5], self.meta, self.args_read[-1])


if __name__ == "__main__":
    unittest.main()
