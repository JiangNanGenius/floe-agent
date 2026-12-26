#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Replay bounded host replies and UI timing without a second page model."""

from concurrent.futures import Future
from copy import deepcopy
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

for name in ("Desktop", "Tools", "Device"):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / name))
from PIL import Image
from store import uid, Reject
import toolbox_scan as scan


class ScannerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.source = self.root / "secret.png"
        self.key, self.other = uid(), uid()
        self.page = dict(id=self.key, width=8, height=4, pageWidth=612, pageHeight=306)
        self.frame = dict(revision=uid(), pages=[self.page])
        self.plan = dict(requestID=uid(), format="png", pageIDs=[self.key])
        self.photo = Image.new("RGBA", (8, 4), "red")
        self.photo.save(self.source)
        self.tool = tool = Mock(index=1, optional={"scanner": 1})
        tool.ui.tr = lambda en, zh: en
        tool.ui.label.side_effect = lambda *a, **kw: Mock()
        tool.jobs.closed = False
        tool.window.root = self.root
        panel = Mock()
        panel.get_mapped.return_value = False
        self.v = v = scan.ScanPage(tool, panel, (1, 1))
        v.worker.shutdown(wait=True)
        v.worker = Mock()
        v.worker.submit.side_effect = lambda fn: Future()
        v.pipe.proc = MagicMock()
        v.pipe.exchange = Mock()
        self.callbacks = []
        tool.ui.glib.idle_add.side_effect = lambda fn, *args: self.callbacks.append((fn, args))
        panel.get_mapped.return_value = True
        v.apply(self.frame, self.photo)
        v.refresh()
        chooser = patch.object(scan, "choose_local")
        self.choose = chooser.start()
        self.addCleanup(chooser.stop)

    def reply(self, reply, before_finish=None):
        v = self.v
        v.pipe.exchange.return_value = deepcopy(reply)
        f = v.pending
        fn, = v.worker.submit.call_args.args
        try:
            f.set_result(fn())
        except Exception as error:
            f.set_exception(error)
        if before_finish:
            before_finish()
        callback, args = self.callbacks.pop(0)
        self.assertFalse(callback(*args))

    def prepare(self):
        self.v.export("png")
        self.reply(dict(self.frame, export=self.plan))
        self.assertEqual(self.actions(), ["prepare"])
        return self.choose.call_args.args[-2]

    def actions(self):
        return [c.args[0]["op"] for c in self.v.pipe.exchange.call_args_list]

    def test_late_prepare_cancels(self):
        self.v.export("png")
        self.reply(dict(self.frame, export=self.plan), self.v.hide)
        self.choose.assert_not_called()
        self.reply(self.frame)
        self.assertEqual(self.actions(), ["prepare", "cancel"])

    def test_chooser_cancel_and_late_accept(self):
        selected = self.prepare()
        self.v.hide()
        path = self.root / "no.png"
        selected(path)
        self.reply(self.frame)
        self.assertFalse(path.exists())
        self.assertEqual(self.actions(), ["prepare", "cancel"])

    def test_output_verified_once(self):
        path = self.root / "out.png"
        self.prepare()(path)
        self.reply(dict(self.frame, export=self.plan))
        with Image.open(path) as image:
            self.assertEqual(image.tobytes(), self.photo.tobytes())
        self.assertEqual(self.actions(), ["prepare", "claim"])
        self.v.status.set_text.assert_called_with("Saved.")
        self.assertEqual(self.v.selected, self.key)

    def test_collision_no_claim(self):
        original = self.source.read_bytes()
        self.prepare()(self.source)
        self.reply(self.frame)
        self.assertEqual(self.actions(), ["prepare", "cancel"])
        self.assertEqual(original, self.source.read_bytes())

    def test_stale_claim(self):
        path = self.root / "old.png"
        self.prepare()(path)
        self.reply({"error": "stale"})
        self.assertFalse(path.exists())
        self.assertEqual(self.actions(), ["prepare", "claim"])
        self.assertIs(self.v.images[self.key], self.photo)

    def test_mismatched_id_never_opens_chooser(self):
        self.v.export("png")
        self.reply(dict(self.frame, export=dict(self.plan, pageIDs=[self.other])))
        self.choose.assert_not_called()
        self.assertTrue(self.v.disconnected)
        self.v.show()
        self.assertEqual(self.actions(), ["prepare"])

    def test_sent_append_survives_hidden_panel(self):
        self.v.choose()
        self.choose.call_args.args[-2](self.source)
        added = dict(self.page, id=self.other)
        new = dict(revision=uid(), pages=[self.page, added])
        self.reply(new, self.v.hide)
        self.assertEqual(self.v.selected, self.other)
        self.assertEqual(self.v.frame, new)
        self.v.pipe.exchange.assert_called_once_with(
            dict(op="append", revision=self.frame["revision"], width=8, height=4, bytesPerRow=32,
                 inputBytes=self.source.stat().st_size))
        self.assertEqual(self.v.images[self.other].tobytes(), self.photo.tobytes())

    def test_append_rejected_no_new_binding(self):
        self.v.choose()
        self.choose.call_args.args[-2](self.source)
        self.reply(dict(error="limit"))
        self.assertEqual(list(self.v.images), [self.key])
        self.assertIs(self.v.frame, self.frame)

    def test_close_before_read_and_lost_reply(self):
        self.v.choose()
        self.choose.call_args.args[-2](self.source)
        close = Mock()
        self.assertTrue(self.v.defer_close(close))
        self.reply(None)
        self.assertFalse(self.actions())
        cb, args = self.callbacks.pop()
        cb(*args)
        close.assert_called_once()
        self.v.pipe.exchange.side_effect = EOFError
        self.v.edit(0)
        self.reply(None)
        self.assertTrue(self.v.disconnected)
        self.v.show()
        self.v.edit(0)
        self.assertEqual(self.actions(), ["remove"])
        self.assertIs(self.v.frame, self.frame)
        self.assertIs(self.v.images[self.key], self.photo)

    def test_duplicate_and_bad_revision(self):
        for reply in (dict(self.frame, pages=[]), dict(revision=uid(), pages=[self.page] * 2)):
            with self.subTest(reply=reply):
                self.v.pipe.proc = MagicMock()
                self.v.pipe.exchange.return_value = reply
                with self.assertRaises(Reject):
                    self.v.pipe.request(self.frame, "remove", pageID=self.key)

    def test_unavailable_old_host(self):
        with patch.object(scan.toolbox_timer, "verify_root", return_value=(1, 1)), \
                patch.object(scan.ScanChannel, "open", side_effect=EOFError) as handshake:
            self.assertIsNone(scan.available(self.root))
            handshake.assert_called_once()


if __name__ == "__main__":
    unittest.main()
