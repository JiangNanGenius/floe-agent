#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
import fcntl
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Device"))
from data_location import Location
from store import Reject, Store, uid


class MoveTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        home = Path(temp.name).resolve()
        override = patch.dict(os.environ, HOME=str(home))
        override.start()
        self.addCleanup(override.stop)
        self.location = Location()
        self.old = self.location.default
        self.old.parent.mkdir(parents=True)
        self.parent = home / "new folder"
        self.parent.mkdir()
        self.new = self.parent / self.old.name
        self.store = Store(self.old, True)
        with self.store.tx() as db:
            self.store.update(db, name="Keep me")
        (self.old / "creative").mkdir()
        (self.old / "creative/test").write_text("example")

    def check_data(self, path):
        with Store(path).tx() as db:
            self.assertEqual(Store.config(db)["name"], "Keep me")
        self.assertEqual((path / "creative/test").read_text(), "example")

    def test_lease_and_roundtrip(self):
        with self.location.session(self.old) as root:
            self.location.schedule(root, self.parent)
            with Location().session(self.old) as other:
                self.assertEqual(other, root)
                self.assertFalse(self.new.exists())
        with Location().session(self.old) as root:
            self.assertEqual(root, self.new)
            self.check_data(root)
            self.location.schedule(root, self.old.parent)
        with Location().session(self.old) as root:
            self.assertEqual(root, self.old)
            self.check_data(root)
        with Location().session(self.parent) as root:
            self.assertEqual(root, self.parent)

    def test_cancel_and_collision(self):
        self.location.schedule(self.old, self.parent)
        self.location.schedule(self.old, None)
        with Location().session(self.old) as root:
            self.assertEqual(root, self.old)
        self.location.schedule(self.old, self.parent)
        self.new.mkdir()
        with Location().session(self.old) as root:
            self.check_data(root)
            self.assertTrue(self.location.read()["failed"])
            self.assertEqual(list(self.new.iterdir()), [])

    def test_busy_service_and_socket_limit(self):
        self.location.schedule(self.old, self.parent)
        with (self.old / "service.lock").open("ab") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with Location().session(self.old) as root:
                self.assertEqual(root, self.old)
                self.assertTrue(self.location.read()["failed"])
        self.check_data(self.old)
        long_path = self.parent / ("x" * 105)
        long_path.mkdir()
        with self.assertRaises(Reject):
            self.location.schedule(self.old, long_path)

    def test_unsafe(self):
        alias = self.parent.parent / "alias"
        alias.symlink_to(self.parent)
        for folder in [alias, self.old, self.old / "creative", self.old.parent]:
            with self.assertRaises(Reject):
                self.location.schedule(self.old, folder)
        self.location.schedule(self.old, self.parent)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Project", self.parent, True, False, workbench=True)
        with Location().session(self.old) as root:
            self.assertEqual(root, self.old)
            self.check_data(root)
        with self.assertRaises(Reject):
            self.location.schedule(self.old, self.parent)

    def test_interrupted_rename_and_missing_drive(self):
        self.location.schedule(self.old, self.parent)
        self.old.rename(self.new)
        with Location().session(self.old) as root:
            self.assertEqual(root, self.new)
            self.check_data(root)
        self.parent.rename(self.parent.with_name("offline"))
        with self.assertRaises((Reject, OSError)), Location().session(self.old):
            self.fail("Missing drive must not create fresh state")
        self.assertFalse(self.old.exists())

    @unittest.skipUnless(Path("/dev/shm").is_dir(), "requires a second filesystem")
    def test_cross_volume(self):
        with tempfile.TemporaryDirectory(dir="/dev/shm") as tmp:
            self.location.schedule(self.old, Path(tmp))
            with patch("data_location._verify_copy", side_effect=OSError("copy error")):
                with Location().session(self.old) as root:
                    self.assertEqual(root, self.old)
                    self.check_data(root)
                self.assertFalse(list(Path(tmp).iterdir()))
            self.location.schedule(self.old, Path(tmp))
            with Location().session(self.old) as root:
                self.assertEqual(root.parent, Path(tmp))
                self.check_data(root)
                self.check_data(next(self.old.parent.glob("floe-linux.backup-*")))


if __name__ == "__main__":
    unittest.main()
