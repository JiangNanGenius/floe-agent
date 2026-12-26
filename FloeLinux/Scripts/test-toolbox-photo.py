#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic image I/O and actual toolbox job lifecycle. No display or model."""

import sys
import tempfile
import unittest
from pathlib import Path
from threading import Event
from unittest.mock import Mock, patch

from PIL import Image

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Tools"), str(BASE / "Desktop"), str(BASE / "Device")]
import toolbox_photo as photo
from toolbox_panel import Jobs


class PhotoTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.path = self.root / "=1+1.png"
        self.image = Image.new("RGB", (320, 200), "white")
        self.image.save(self.path)
        self.original = self.path.read_bytes()
        self.stop = Event()

    def test_switch_before_gesture_reply(self):
        from concurrent.futures import Future
        for moved in (False, True):
            for released in (False, True):
                with self.subTest(moved=moved, released=released):
                    v = photo.PhotoPage.__new__(photo.PhotoPage)
                    v.page, v.ui, v.picture, v.status = Mock(), Mock(), Mock(), Mock()
                    v.sync, v.resize, v.pipe = Mock(), Mock(), Mock()
                    v.worker, v.files = Mock(), Mock(busy=False, dialog=None)
                    v.closed = v.exporting = False
                    v.pointer = v.pending = None
                    v.source, v.moves, v.size = (self.image, {"imageID": "first"}), [], (1, 1)
                    v.page.get_mapped.return_value = True
                    work, callbacks, observed = [], [], []
                    v.worker.submit.side_effect = lambda run: work.append(run) or Future()
                    v.ui.glib.idle_add.side_effect = lambda *args: callbacks.append(args)

                    def request(action):
                        self.assertEqual(action["imageID"], "first")
                        observed.append(action["op"])
                        return {"imageID": "first"}

                    def complete():
                        with patch.object(photo, "paint"):
                            v.pending.set_result(work.pop(0)())
                        callback, *args = callbacks.pop(0)
                        callback(*args)
                        return callback, args

                    v.pipe.request.side_effect = request
                    v.down(None, 0, 0)
                    if moved:
                        complete()
                        v.move(1, 1, "move")
                        v.move(2, 2, "move")
                    if released:
                        v.move(3, 3, "up")
                    v.page.get_mapped.return_value = False
                    v.hide()
                    while work:
                        callback, args = complete()
                    want = ["down"] + (["move"] if moved else [])
                    if moved and released:
                        want.append("move")
                    self.assertEqual(observed, want + ["up" if released else "cancel"])
                    self.assertIsNone(v.pending)
                    self.assertFalse(v.moves)
                    v.down(None, 4, 4)
                    self.assertIsNone(v.pointer)
                    v.source = replacement = (self.image, {"imageID": "second"})
                    v.pending = current = Future()
                    callback(*args)
                    self.assertIs(v.source, replacement)
                    self.assertIs(v.pending, current)

    def test_orientation(self):
        tags = Image.Exif()
        for filetype in ("JPEG", "PNG"):
            for value in (1, 2, 3, 4, 5, 6, 7, 8, 0, 9, 99):
                with self.subTest(filetype=filetype, value=value):
                    tags[274] = value
                    self.image.save(self.path, filetype, exif=tags)
                    if not 1 <= value <= 8:
                        with self.assertRaises(photo.Problem):
                            photo.read_image(self.path, self.stop)
                        # Measurement accuracy requires stricter input than an ordinary canvas.
                        photo.store.image(self.path.read_bytes())
                        continue
                    frame = photo.read_image(self.path, self.stop)
                    self.assertEqual(frame.size, (200, 320) if value >= 5 else (320, 200))
                    self.assertFalse(frame.info)
                    self.assertEqual(frame.mode, "RGBA")

    def test_local_only(self):
        link, bad = self.root / "link.png", self.root / "bad.png"
        link.symlink_to(self.path)
        bad.write_bytes(b"bad")
        for path in (self.root, link, bad, self.root / "missing.png"):
            self.assertRaises(photo.Problem, photo.read_image, path, self.stop)
        with bad.open("wb") as f:
            f.truncate(12 * photo.store.MIB + 1)
        self.assertRaises(photo.Problem, photo.read_image, bad, self.stop)
        self.stop.set()
        self.assertIsNone(photo.read_image(self.path, self.stop))

    def test_png_export(self):
        self.image.info["icc_profile"] = b"synthetic"
        output = self.root / "marked.PNG"
        photo.save_png(output, self.image, self.stop)
        with Image.open(output) as saved:
            self.assertEqual(saved.format, "PNG")
            self.assertEqual(self.image.tobytes(), saved.tobytes())
            self.assertFalse(saved.info)
        self.assertEqual(self.image.info["icc_profile"], b"synthetic")
        self.assertRaises(photo.Problem, photo.save_png, self.path, self.image, self.stop)
        self.assertRaises(photo.Problem, photo.save_png, self.root / "bad.csv", self.image, self.stop)
        self.assertEqual(self.path.read_bytes(), self.original)
        self.assertEqual(set(self.root.iterdir()), {output, self.path})

    def test_cancel_before_publication(self):
        path = self.root / "new.png"
        publish = photo.store.export_new

        def cancel(*args):
            self.stop.set()
            return publish(*args)

        with patch.object(photo.store, "export_new", cancel):
            self.assertRaises(photo.Problem, photo.save_png, path, self.image, self.stop)
        self.assertEqual(list(self.root.iterdir()), [self.path])

    def controls(self):
        self.polls, self.seen = [], []
        self.page, self.status = Mock(), Mock()
        self.page.get_mapped.return_value = True
        self.jobs = Jobs(lambda ms, poll: self.polls.append(poll))
        self.addCleanup(self.jobs.close)
        self.tool = Mock(jobs=self.jobs, interrupt={}, index=1, panels=[None, self.page])
        self.tool.ui.tr = lambda en, zh: en
        self.source = object()
        return photo.PhotoFiles(self.tool, self.page, self.status, self.seen.append, lambda: self.source)

    def test_late_read_after_change_cancel_or_close(self):
        files = self.controls()
        other = self.root / "other.png"
        Image.new("RGB", (30, 20)).save(other)
        files.start(self.path)
        self.jobs.pending[1].result(timeout=2)
        files.start(other)
        self.jobs.pending[1].result(timeout=2)
        for poll in self.polls:
            self.assertFalse(poll())
        self.assertEqual([im.size for im in self.seen], [(30, 20)])
        for cancel in (files.cancel, self.tool.interrupt[1], self.jobs.close):
            files.start(self.path)
            self.jobs.pending[1].result(timeout=2)
            cancel()
            self.assertFalse(self.polls[-1]())
            self.assertEqual(len(self.seen), 1)

    def test_unchanged_frame_required_for_open_and_export(self):
        files = self.controls()
        files.start(self.path)
        self.jobs.pending[1].result(timeout=2)
        self.source = object()
        self.assertFalse(self.polls[-1]())
        self.assertFalse(self.seen)
        dialog = Mock()
        self.tool.window.modal.return_value = (dialog, None)
        render = Mock()
        files.choose(render)
        self.source = object()
        self.tool.ui.button.call_args.args[1]()
        dialog.close.assert_called_once()
        render.assert_not_called()
        self.assertIsNone(self.jobs.pending)

    def test_change_between_encoding_and_publication(self):
        files = self.controls()
        output = self.root / "new.png"
        publish = photo.store.export_new

        def replace(*args):
            self.source = object()
            return publish(*args)

        with patch.object(photo.store, "export_new", replace):
            files.start(output, lambda source: self.image)
            with self.assertRaises(photo.Problem):
                self.jobs.pending[1].result(timeout=2)
        self.assertFalse(self.polls[-1]())
        self.assertFalse(output.exists())
        self.assertEqual(list(self.root.iterdir()), [self.path])

    def test_exit_while_rendering(self):
        files = self.controls()
        started, release = Event(), Event()
        self.addCleanup(release.set)
        output = self.root / "output.png"

        def draw(source):
            self.assertIs(source, self.source)
            started.set()
            self.assertTrue(release.wait(2))
            return self.image

        files.start(output, draw)
        future = self.jobs.pending[1]
        self.assertTrue(started.wait(2))
        files.cancel()
        release.set()
        future.result(timeout=2)
        self.assertFalse(self.polls[-1]())
        self.assertFalse(output.exists())

    def test_chooser_and_stale_accept(self):
        files = self.controls()
        dialog = Mock()
        self.tool.window.modal.return_value = (dialog, None)
        files.choose()
        files.choose()
        self.tool.window.modal.assert_called_once()
        dialog.present.assert_called_once()
        accept = self.tool.ui.button.call_args.args[1]
        dialog.connect.call_args.args[1](dialog)
        accept()
        self.assertFalse(self.polls)
        self.assertFalse(self.seen)


if __name__ == "__main__":
    unittest.main()
