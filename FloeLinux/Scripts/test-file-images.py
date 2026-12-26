#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic local file previews. No photo library, network or system viewer."""

import io
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import creative_store
import local_reading as local
from store import Reject, uid

try:
    from PIL import Image
except ImportError:
    Image = None


@unittest.skipIf(Image is None, "optional Pillow not installed")
class Pictures(unittest.TestCase):
    def setUp(self):
        base["Drafts"].setUp(self)
        self.folder = self.root / "photos"
        self.folder.mkdir()
        self.path = self.folder / "test.PNG"
        self.save()

    def save(self, size=(21, 19), **flags):
        with Image.new("RGB", size, "red") as image:
            image.save(self.path, **flags)

    def read(self, current=lambda: True):
        return local.read_picture(self.store.root, self.grant, "photos/"+self.path.name, current)

    def check(self, stamp, project=None):
        local.check_picture(self.store.root, project or self.grant, "photos/"+self.path.name, stamp)

    def test_fit_orientation_and_original(self):
        self.save((2400, 1200))
        original = self.path.read_bytes()
        stamp, size, fit, data = self.read()
        self.check(stamp)
        self.assertEqual(size, (2400, 1200))
        self.assertEqual(fit, (1600, 800))
        self.assertEqual(len(data), 1600 * 800 * 4)
        self.assertEqual(data[:4], bytes((255, 0, 0, 255)))
        self.assertEqual(original, self.path.read_bytes())
        self.path = self.folder / "turn.jpg"
        exif = Image.Exif()
        exif[274] = 6
        self.save(exif=exif)
        self.assertEqual(self.read()[1:3], ((19, 21), (19, 21)))
        with self.store.tx() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM tasks").fetchone())

    def test_no_fallback_for_bad_animated_or_large(self):
        raw = self.path.read_bytes()
        for bad in (raw[:24], b"<html>", b"x" * (12 * 1024 * 1024 + 1)):
            self.path.write_bytes(bad)
            with self.assertRaises((Reject, ValueError)):
                self.read()
        self.save((4097, 1))
        with self.assertRaises(ValueError):
            self.read()
        self.save(save_all=True, append_images=[Image.new("RGB", (21, 19), "blue")])
        with self.assertRaises(ValueError):
            self.read()
        self.path = self.folder / "fake.jpg"
        self.path.write_bytes(raw)
        with self.assertRaises(Reject):
            self.read()

    def test_same_name_and_revocation(self):
        stamp = self.read()[0]
        (self.other / "photos").mkdir()
        (self.other / "photos/test.PNG").write_bytes(self.path.read_bytes())
        with self.assertRaises(Reject):
            self.check(stamp, self.second)
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0 WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.check(stamp)
        with self.assertRaises(Reject):
            self.read()

    def test_new_grant_inside(self):
        stamp = self.read()[0]
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Nested", self.folder, True, False, workbench=True)
        with self.assertRaises(Reject):
            self.check(stamp)
        with self.assertRaises(Reject):
            self.read()

    def test_links_and_root_replacement(self):
        stamp = self.read()[0]
        original = self.path.with_name("source.png")
        self.path.rename(original)
        self.path.symlink_to(original)
        with self.assertRaises(Reject):
            self.read()
        self.path.unlink()
        self.path.hardlink_to(original)
        with self.assertRaises(Reject):
            self.read()
        self.root.rename(self.root.with_name("previous"))
        self.folder.mkdir(parents=True)
        self.save()
        with self.assertRaises(Reject):
            self.check(stamp)
        with self.assertRaises(Reject):
            self.read()

    def test_late_or_changed_during_decode(self):
        with self.assertRaises(Reject):
            self.read(lambda: False)
        old = creative_store.image
        def replace(raw):
            self.path.unlink()
            self.path.write_bytes(raw)
            return old(raw)
        with patch.object(creative_store, "image", side_effect=replace):
            with self.assertRaises(Reject):
                self.read()
        steps = iter((True, True, False))
        with self.assertRaises(Reject):
            self.read(lambda: next(steps))

    def test_same_bytes_recreated_while_displayed(self):
        stamp = self.read()[0]
        raw = self.path.read_bytes()
        self.path.unlink()
        self.path.write_bytes(raw)
        with self.assertRaises(Reject):
            self.check(stamp)
        self.check(self.read()[0])

    def test_missing_decoder(self):
        with patch.dict(sys.modules, {"PIL": None}):
            with self.assertRaises(ImportError):
                self.read()


if __name__ == "__main__":
    unittest.main()
