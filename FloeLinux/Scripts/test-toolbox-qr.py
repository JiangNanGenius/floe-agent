#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic image and UI boundary checks. The pipe peer supplies results, never decodes."""

from pathlib import Path
from threading import Event
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import Mock, patch
import os
import subprocess
import sys
import tempfile
import unittest

from PIL import Image

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Tools"), str(BASE / "Desktop"), str(BASE / "Device")]
import toolbox_qr as qr
import toolbox_timer
from store import verify_root, Reject
from toolbox_panel import Jobs, Catalog, Toolbox
from floe_tools import Problem


PEER = r"""
import base64, json, sys, time
mode = sys.argv[1]
def send(value):
    print(json.dumps(value), end="\r\n", flush=True)
send({"v":True if mode=="old" else 1, "op":"qrRead","event":"ready"})
if mode in ("probe","old"):
    sys.exit(1 if sys.stdin.buffer.read() else 0)
begin = json.loads(sys.stdin.buffer.readline())
assert begin == {"op":"begin","width":257,"height":256}
if mode == "stall":
    time.sleep(12)
data = bytearray()
while True:
    size = min(65536, 257*256-len(data))
    send({"op":"read","offset":len(data)+(mode=="wrong"),"maximumBytes":size})
    reply = json.loads(sys.stdin.buffer.readline())
    assert set(reply) == {"op","offset","data"} and reply["offset"] == len(data) and reply["op"] == "chunk"
    chunk = base64.b64decode(reply["data"], validate=True)
    assert len(chunk) == size
    if size == 0:
        break
    data.extend(chunk)
assert data == bytes([255,0,127]) + bytes([255])*(257*256-3)
if mode=="cut":
    sys.exit(0)
if mode=="limit":
    send({"error":"limit"})
    sys.exit(0)
items = {"empty":[],"blank":[""],"large":["x"*8193],"many":["X"]*65,
         "max":["x"*8192]*64,"bad":[False]}.get(mode,["a\nb", "a\nb", " e\u0301 ", ""])
send({"results":items})
if mode=="double":
    sys.stdin.buffer.read()
    send({"results":["again"]})
sys.exit(1 if mode=="failed" else 0)
"""


class QRTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.path = self.root / "local test.png"
        # Transpose orientation. Verify white compositing before transport.
        image = Image.new("RGBA", (256, 257))
        image.putpixel((0, 1), (0, 0, 0, 255))
        image.putpixel((0, 2), (0, 0, 0, 128))
        exif = image.getexif()
        exif[274] = 5
        image.save(self.path, exif=exif)
        self.root_id = verify_root(self.root, True)
        self.source = self.path, qr.identity(self.path.lstat())
        self.cancel = Event()
        self.mode = "normal"
        self.procs = []
        spawn = subprocess.Popen

        def start(args, **kw):
            self.assertEqual(args[-1], "--qr-read")
            self.assertNotIn(str(self.path), args)
            proc = spawn([sys.executable, "-IB", "-c", PEER, self.mode], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            self.procs.append(proc)
            return proc

        fake = patch.object(subprocess, "Popen", side_effect=start)
        fake.start()
        self.addCleanup(fake.stop)

    def read(self, mode="normal", advance=None):
        self.mode = mode
        pipe = qr.QRChannel(self.root, self.root_id)
        try:
            return pipe.read(self.source, self.cancel, advance or Mock())
        finally:
            self.assertIsNone(pipe.proc)
            self.assertTrue(all(p.poll() is not None for p in self.procs))

    def test_probe_no_payload_old_handshake(self):
        self.mode = "probe"
        self.assertEqual(qr.available(self.root), self.root_id)
        self.assertEqual(self.procs[-1].returncode, 0)
        self.mode = "old"
        self.assertIsNone(qr.available(self.root))
        self.assertEqual(self.procs[-1].returncode, 0)
        with patch.object(qr.QRChannel, "exchange") as send, self.assertRaises(Reject):
            self.read("old")
        send.assert_not_called()

    def test_direction_alpha_two_blocks_eof_and_order(self):
        progress = Mock()
        self.assertEqual(self.read(advance=progress), ["a\nb", "a\nb", " e\u0301 ", ""])
        self.assertEqual([c.args for c in progress.call_args_list],
                         [(0,65792), (65536,65792), (65792,65792)])
        self.assertEqual(len(self.procs), 1)

    def test_no_code_empty_string_and_maximum(self):
        self.assertEqual(self.read("empty"), [])
        self.assertEqual(self.read("blank"), [""])
        self.assertEqual(self.read("max"), ["x"*8192]*64)

    def test_bad_frames_never_retry(self):
        for n, mode in enumerate(("wrong","cut","double","failed","limit","many","large","bad"), 1):
            with self.subTest(mode=mode), self.assertRaises((Reject, Problem)):
                self.read(mode)
            self.assertEqual(len(self.procs), n)

    def test_cancel_before_eof(self):
        def advance(offset, size):
            if size == offset:
                self.cancel.set()
        with self.assertRaises(Reject):
            self.read(advance=advance)
        self.assertEqual(len(self.procs), 1)

    def test_stalled_host_cancel(self):
        sent = Event()
        exchange = qr.QRChannel.exchange

        def observed(pipe, action):
            sent.set()
            return exchange(pipe, action)

        with patch.object(qr.QRChannel, "exchange", observed), ThreadPoolExecutor(max_workers=1) as pool:
            result = pool.submit(self.read, "stall")
            self.assertTrue(sent.wait(3))
            self.cancel.set()
            with self.assertRaises(Reject):
                result.result(timeout=2)

    def test_replaced_before_eof(self):
        def advance(offset, size):
            if size == offset:
                other = self.root / "other.png"
                other.write_bytes(self.path.read_bytes())
                os.replace(other, self.path)
        with self.assertRaises(Problem):
            self.read(advance=advance)

    def test_bad_or_nonlocal_images_never_reach_pipe(self):
        for name, data in (("empty", b""), ("broken", b"xyz")):
            path = self.root / name
            path.write_bytes(data)
            self.source = path, qr.identity(path.lstat())
            with self.assertRaises(Problem):
                self.read()
        link = self.root / "link"
        link.symlink_to(self.path)
        with self.assertRaises(Problem):
            qr.identity(link.lstat())
        self.assertFalse(self.procs)


class UI(unittest.TestCase):
    def setUp(self):
        self.tool, self.page = tool, page = Mock(), Mock()
        tool.ui.tr = lambda en, zh: en
        tool.panels = [page]
        tool.index = 0
        tool.window.root = BASE
        tool.jobs = Jobs(Mock())
        self.addCleanup(tool.jobs.close)
        self.reader = v = qr.QRReader(tool, page, (1, 2))
        self.assertIs(v.jobs.worker, tool.jobs.worker)
        self.addCleanup(v.jobs.close)
        v.input = Mock()
        self.buffer = v.input.get_buffer.return_value
        self.buffer.get_bounds.return_value = (0,1)
        self.buffer.get_text.return_value = "typed"
        self.clip = page.get_clipboard.return_value
        self.picks, self.responses = [], []
        v.jobs.run = lambda task, finish: self.responses.append(finish)
        pick = patch.object(qr, "choose_local", lambda *args: self.picks.append(args[-2]))
        pick.start()
        self.addCleanup(pick.stop)
        verify = patch.object(qr.QRChannel, "verify")
        verify.start()
        self.addCleanup(verify.stop)

    def test_selection_cancel_and_late_choice(self):
        v = self.reader
        previous = ["first"]
        v.show(previous)
        v.choose()
        self.picks[-1](None)
        self.assertIs(v.results, previous)
        v.choose()
        v.leave()
        v.choose()
        self.picks[-2](Path(__file__))
        self.assertFalse(self.responses)
        self.assertIs(v.results, previous)
        self.picks[-1](Path(__file__))
        self.assertIsNone(v.results)
        self.responses[-1](None, Problem("bad image", "坏图"))
        v.status.set_text.assert_called_with("bad image")
        self.assertIsNone(v.results)
        self.buffer.set_text.assert_not_called()
        self.clip.set.assert_not_called()

    def test_stale_finish_after_reselect_or_leave(self):
        v = self.reader
        for _ in range(3):
            v.choose()
            self.picks[-1](Path(__file__))
        self.responses[0](["a"], None)
        self.assertIsNone(v.results)
        self.assertIsNotNone(v.request)
        self.responses[2](["b"], None)
        self.responses[1](None, Problem("stale", "过期"))
        self.assertEqual(v.results, ["b"])
        v.choose()
        self.picks[-1](Path(__file__))
        v.leave()
        self.responses[-1](["late"], None)
        self.assertIsNone(v.results)
        self.buffer.set_text.assert_not_called()

    def test_result_index_and_generation_are_independent(self):
        v = self.reader
        rows = ["one\ntwo", "one\ntwo", "  ", "", "e\u0301", "https://example.invalid/", "字"*341+"ab", "X"*8192]
        v.show(rows)
        self.clip.set.assert_not_called()
        self.buffer.set_text.assert_not_called()
        for i, text in enumerate(rows):
            v.apply(rows, i, False)
            self.clip.set.assert_called_with(text)
            self.buffer.reset_mock()
            v.apply(rows, i, True)
            if text:
                self.buffer.set_text.assert_called_once_with(text)
            else:
                self.buffer.set_text.assert_not_called()
        self.buffer.reset_mock()
        self.buffer.get_text.return_value = rows[0]
        v.apply(rows, 0, True)
        v.composing = True
        v.apply(rows, 7, True)
        v.composing = False
        v.reset()
        v.apply(rows, 1, True)
        self.buffer.set_text.assert_not_called()
        self.assertIsNone(self.tool.jobs.pending)

    def test_same_worker_independent_cancel_and_completion(self):
        t, v = self.tool, self.reader
        v.jobs = Jobs(t.jobs.timer, worker=t.jobs.worker)
        self.addCleanup(v.jobs.close)
        ready, seen = [], []
        for jobs, value in ((t.jobs, "preview"), (v.jobs, "old")):
            jobs.run(lambda *_, text=value: text, lambda result, _: seen.append(result))
            jobs.pending[1].result(timeout=2)
            ready.append(t.jobs.timer.call_args.args[1])
        v.cancel()
        v.jobs.run(lambda *_: "new", lambda result, _: seen.append(result))
        v.jobs.pending[1].result(timeout=2)
        ready.append(t.jobs.timer.call_args.args[1])
        self.assertFalse(ready[1]())
        self.assertTrue(v.jobs.pending)
        self.assertFalse(ready[0]())
        self.assertFalse(ready[2]())
        self.assertEqual(seen, ["preview", "new"])

    def test_same_read_cannot_reenter_after_selection(self):
        v = self.reader
        v.choose()
        callback = self.picks[-1]
        callback(Path(__file__))
        callback(Path(__file__))
        self.assertEqual(len(self.responses), 1)
        self.responses[-1]([], None)
        self.assertEqual(v.results, [])
        v.status.set_text.assert_called_with("No QR code found")
        self.responses[-1](["out of order"], None)
        self.assertEqual(v.results, [])

    def test_explicit_long_replacement_and_empty_input(self):
        t, v, p = self.tool, self.reader, self.page
        t.reader, t.interrupt = v, {}
        buttons = {}
        def button(label, action, *args, **kw):
            buttons[label] = Mock()
            return buttons[label]
        t.ui.button.side_effect = button
        view = p.get_last_child.return_value.get_child.return_value
        buf = view.get_buffer.return_value
        buf.get_bounds.return_value = (0, 1)
        value = ["draft"]
        buf.get_text.side_effect = lambda *args: value[0]
        with patch("toolbox_panel.editor", return_value=buf):
            Toolbox.qr(t, p)
        reset, check_size = [call.args[1] for call in buf.connect.call_args_list]
        def replace(text):
            value[0] = ""
            check_size(buf, None, text, len(text.encode()))
            buf.stop_emission_by_name.assert_not_called()
            value[0] = text
            reset()
        buf.set_text.side_effect = replace
        values = ["", "Y"*1024, "字"*341+"XY", "x"*8192]
        v.show(values)
        for i in range(4):
            v.apply(values, i, True)
            if i == 0:
                self.assertEqual(value[0], "draft")
                continue
            self.assertEqual(value[0], values[i])
            buttons["Generate"].set_sensitive.assert_called_with(i == 1)
            buttons["Save PNG"].set_sensitive.assert_called_with(False)
            self.assertFalse(v.inserting)
        check_size(buf, None, "x", 1)
        buf.stop_emission_by_name.assert_called_once_with("insert-text")

    def test_directory_generation_and_read_independent(self):
        for encoder, reader in ((False,False), (True,False), (False,True), (True,True)):
            ui, window = Mock(), Mock()
            ui.tr = lambda en, zh: en
            ui.gtk.SearchEntry.return_value.get_text.return_value = "read qr"
            with patch("toolbox_panel.tools.has_qr", return_value=encoder):
                c = Catalog(window, ui)
                window.async_call.call_args.args[1]((True, True, True, None, reader))
                self.assertEqual(c.has_qr, encoder or reader)
                self.assertEqual(c.optional["photoMeasure"], 5 + int(encoder or reader))
                self.assertEqual(c.optional["timer"], 7 + int(encoder or reader))
                self.assertEqual(len(c.items), 8 + int(encoder or reader))


if __name__ == "__main__":
    unittest.main()
