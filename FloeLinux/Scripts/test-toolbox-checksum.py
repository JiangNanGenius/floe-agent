#!/usr/bin/python3 -I
# SPDX-License-Identifier: MPL-2.0
"""GTK boundaries and transport only. Known digest from the Apple abc fixture."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Event
from unittest.mock import Mock, patch
import os
import sys
import tempfile
import unittest

for folder in ("Desktop", "Device", "Tools"):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / folder))
import toolbox_checksum as m
from toolbox_panel import Jobs
from store import Reject, encode, verify_root

ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
FINAL = dict(algorithm="sha256", byteCount=3, hexadecimal=ABC)


def read(offset, maximum):
    return dict(op="read", offset=offset, maximumBytes=maximum)


class Source(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.a = self.root / "报价 1.csv"
        self.a.write_bytes(b"abc")
        self.pipe = m.ChecksumChannel(self.root, verify_root(self.root, True))
        self.pipe.proc = True
        self.pipe.exchange = Mock()
        self.pipe.close = Mock()
        self.cancel = Event()
        self.advance = Mock()

    def source(self):
        return self.a, m.identity(self.a.lstat())

    def calculate(self, source=None, text=b"abc"):
        return self.pipe.calculate(source, text, "sha256", self.cancel, self.advance)

    def test_large_nonblocking_frame(self):
        rd, wr = os.pipe()
        os.set_blocking(wr, False)
        frame = dict(op="compare", candidate="测" * 43000, filename="报价 1.csv")
        with os.fdopen(rd, "rb", 0) as reader, os.fdopen(wr, "wb", 0) as writer:
            self.pipe.proc = Mock(stdin=writer, stdout=reader)
            self.pipe.receive = Mock()
            self.pipe.__dict__.pop("exchange")
            with ThreadPoolExecutor(max_workers=1) as pool:
                received = pool.submit(reader.read)
                try:
                    self.pipe.exchange(frame)
                finally:
                    writer.close()
                self.assertEqual(received.result(timeout=2), encode(frame) + b"\n")

    def test_file_and_compare(self):
        self.pipe.exchange.side_effect = [read(0, 3), read(3, 0), FINAL, {"comparison": "match"}]
        src = self.source()
        self.assertEqual(self.calculate(src), ABC)
        with patch("os.open", side_effect=AssertionError("reopened")):
            self.assertEqual(self.pipe.compare(src, ABC, self.cancel), "match")
        self.assertEqual([c.args[0] for c in self.pipe.exchange.call_args_list], [
            dict(op="begin", algorithm="sha256", kind="file", byteCount=3),
            dict(op="chunk", offset=0, data="YWJj"), dict(op="chunk", offset=3, data=""),
            dict(op="compare", filename=self.a.name, candidate=ABC)])
        self.advance.assert_called_with(3, 3)

    def test_empty_and_raw_utf8(self):
        for data, value in [(b"", None), ("e\u0301".encode(), "ZcyB"), ("é ".encode(), "w6kg")]:
            self.pipe.exchange.reset_mock()
            self.pipe.exchange.side_effect = ([read(0, 3)] if value else []) + [read(len(data), 0), {"error": "changed"}]
            with self.assertRaises(Reject):
                self.calculate(text=data)
            frames = [c.args[0] for c in self.pipe.exchange.call_args_list]
            self.assertEqual(frames[0]["kind"], "text")
            self.assertEqual([f["data"] for f in frames[1:]], [value, ""] if value else [""])

    def test_oversize_text_and_no_handshake(self):
        with self.assertRaises(m.Problem):
            self.calculate(text=b"x" * (m.MIB + 1))
        self.pipe.proc = None
        self.pipe.open = Mock(side_effect=Reject("invalid"))
        with self.assertRaises(Reject):
            self.calculate()
        self.pipe.exchange.assert_not_called()

    def test_multiblock_requires_final_response(self):
        self.pipe.exchange.side_effect = [read(0, 65536), read(65536, 1), read(65537, 0), EOFError()]
        with self.assertRaises(EOFError):
            self.calculate(text=b"a" * 65537)
        frames = [c.args[0] for c in self.pipe.exchange.call_args_list]
        self.assertEqual([frame["offset"] for frame in frames[1:]], [0, 65536, 65537])
        self.assertEqual(len(frames[1]["data"]), 87384)
        self.assertEqual(frames[2]["data"], "YQ==")
        self.assertEqual(frames[3]["data"], "")
        self.pipe.close.assert_called_once()

    def test_probe_never_passes_user_input(self):
        with patch.object(m.ChecksumChannel, "open", side_effect=EOFError()), \
                patch.object(m.ChecksumChannel, "exchange") as exchange:
            self.assertIsNone(m.available(self.root))
            exchange.assert_not_called()
        with patch.object(m.ChecksumChannel, "open"), patch.object(m.ChecksumChannel, "exchange") as exchange:
            exchange.return_value = {"algorithms": ["sha256"]}
            self.assertIsNone(m.available(self.root))
            exchange.return_value = {"algorithms": list(m.ALGORITHMS)}
            self.assertEqual(m.available(self.root)[1], list(m.ALGORITHMS))
            self.assertTrue(all(c.args == ({"op": "algorithms"},) for c in exchange.call_args_list))

    def test_wrong_requests_and_bad_final(self):
        for reply in (read(0, 4), read(0, 0), read(1, 2), read(False, 3), {"error": "limit"}, FINAL):
            with self.subTest(reply=reply), self.assertRaises(Reject):
                self.pipe.exchange.return_value = reply
                self.calculate()
        for reply in (dict(FINAL, algorithm="crc32"), dict(FINAL, hexadecimal="z"*64),
                      dict(FINAL, byteCount=4), dict(FINAL, byteCount=True)):
            with self.subTest(reply=reply), self.assertRaises(Reject):
                self.pipe.exchange.side_effect = [read(0, 3), read(3, 0), reply]
                self.calculate()

    def test_replaced_truncated_or_link(self):
        for kind in ("copy", "truncated", "link"):
            self.a.unlink()
            self.a.write_bytes(b"abc")
            src = self.source()
            other = self.root / "other"
            other.write_bytes(b"abc")
            if kind == "copy":
                other.replace(self.a)
            elif kind == "link":
                self.a.unlink()
                self.a.symlink_to(other)
            else:
                self.a.write_bytes(b"")
            with self.subTest(kind=kind), self.assertRaises(m.Problem):
                self.calculate(src)
        self.pipe.exchange.assert_not_called()

    def test_cancel_and_replacement_before_eof(self):
        for mode in ("cancel", "replace"):
            src = self.source()
            self.pipe.exchange.reset_mock()
            self.cancel.clear()

            def request(_):
                if self.pipe.exchange.call_count == 1:
                    return read(0, 3)
                if mode == "cancel":
                    self.cancel.set()
                else:
                    changed = self.root / "new"
                    changed.write_bytes(b"abc")
                    changed.replace(self.a)
                return read(3, 0)

            self.pipe.exchange.side_effect = request
            with self.assertRaises((m.Problem, Reject)):
                self.calculate(src)
            self.assertEqual(self.pipe.exchange.call_count, 2)
            self.pipe.close.assert_called()

    def test_compare_no_restart(self):
        self.pipe.proc = None
        self.pipe.open = Mock()
        with self.assertRaises(Reject):
            self.pipe.compare(None, ABC, self.cancel)
        self.pipe.open.assert_not_called()
        self.pipe.exchange.assert_not_called()


class Events(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.a = self.root / "报价 1.csv"
        self.a.write_bytes(b"abc")
        self.polls = {}
        self.tick = 0

        def timer(delay, callback):
            self.tick += 1
            self.polls[self.tick] = callback
            return self.tick

        self.tool = tool = Mock(index=4, interrupt={}, panels=[Mock() for _ in range(5)])
        tool.jobs = Jobs(timer)
        tool.window.root = self.root
        tool.ui.tr = lambda en, cn: en
        tool.ui.glib.timeout_add.side_effect = timer
        tool.ui.glib.source_remove.side_effect = self.polls.pop
        tool.ui.box.side_effect = lambda *args, **kw: Mock()
        tool.ui.button.side_effect = lambda text, fn, *args, **kw: Mock(click=fn)
        tool.ui.gtk.DropDown.new_from_strings.side_effect = lambda items: Mock(get_selected=lambda: 0)
        with patch.object(m, "editor", side_effect=[Mock(), Mock()]):
            self.v = v = m.ChecksumPage(tool, ((1, 2), list(m.ALGORITHMS)))
        self.addCleanup(tool.jobs.close)
        self.addCleanup(v.shutdown)
        v.pipe = Mock()
        v.pipe.calculate.return_value = ABC
        v.expected.get_bounds.return_value = (0, 0)
        v.expected.get_text.return_value = ""

    def finish(self):
        self.tool.jobs.pending[1].result(timeout=2)
        key = min(self.polls)
        self.assertFalse(self.polls.pop(key)())

    def test_replace_after_worker_before_poll(self):
        self.v.picked(self.a)
        self.tool.jobs.pending[1].result(timeout=2)
        other = self.root / "new"
        other.write_bytes(b"abc")
        other.replace(self.a)
        self.finish()
        self.assertIsNone(self.v.output.value)
        self.v.output.status.set_text.assert_called_with(m.CHANGED[0])

    def test_cancel_and_leave_and_reselect(self):
        v = self.v
        for action in (v.cancel, v.leave, v.changed):
            v.picked(self.a)
            self.tool.jobs.pending[1].result(timeout=2)
            action()
            self.assertFalse(self.polls.pop(min(self.polls))())
            self.assertIsNone(v.output.value)
        v.picked(self.a)
        self.tool.jobs.pending[1].result(timeout=2)
        other = self.root / "Beta" / self.a.name
        other.parent.mkdir()
        other.write_bytes(b"different")
        v.pipe.calculate.return_value = "0" * 64
        v.picked(other)
        self.assertFalse(self.polls.pop(min(self.polls))())
        self.assertIsNone(v.output.value)
        self.finish()
        self.assertEqual(v.output.value, "0" * 64)
        self.assertEqual(v.source()[0], other)

    def test_expected_changed_twice_during_compare(self):
        v = self.v
        v.picked(self.a)
        self.finish()
        v.pipe.compare.side_effect = ["match", "mismatch"]
        v.expected.get_text.return_value = ABC
        v.compare()
        self.polls.pop(v.delay)()
        v.expected.get_text.return_value = "0" * 64
        v.compare()
        self.finish()
        v.output.status.set_text.assert_called_with("")
        self.polls.pop(v.delay)()
        self.finish()
        v.output.status.set_text.assert_called_with("Checksums do not match")
        v.expected.get_text.return_value = ""
        v.compare()
        v.output.status.set_text.assert_called_with("")
        self.assertEqual(v.output.value, ABC)
        self.assertEqual(v.pipe.calculate.call_count, 1)
        self.assertEqual(v.pipe.compare.call_count, 2)

    def test_root_invalid_at_delivery(self):
        v = self.v
        v.picked(self.a)
        self.tool.jobs.pending[1].result(timeout=2)
        v.pipe.verify.side_effect = Reject("notShared")
        self.finish()
        self.assertIsNone(v.output.value)
        self.assertFalse(v.pipe.compare.called)

    def test_clear_inflight_compare_and_reuse(self):
        v = self.v
        v.picked(self.a)
        self.finish()
        v.pipe.compare.return_value = "match"
        v.expected.get_text.return_value = ABC
        v.compare()
        self.polls.pop(v.delay)()
        v.expected.get_text.return_value = ""
        v.compare()
        self.finish()
        v.output.status.set_text.assert_called_with("")
        self.assertEqual(v.output.value, ABC)
        v.pipe.compare.side_effect = EOFError()
        v.expected.get_text.return_value = ABC
        v.compare()
        self.polls.pop(v.delay)()
        self.tool.jobs.pending[1].exception(timeout=2)
        self.assertFalse(self.polls.pop(min(self.polls))())
        v.output.status.set_text.assert_called_with("Verify again to compare.")
        self.assertEqual(v.output.value, ABC)
        self.assertEqual(v.pipe.calculate.call_count, 1)

    def test_literal_backslash_is_not_a_manifest_path(self):
        path = self.root / "Beta\\name"
        path.write_bytes(b"abc")
        v = self.v
        v.expected.get_text.return_value = ABC
        v.picked(path)
        self.finish()
        self.assertEqual(v.output.value, ABC)
        self.assertIsNone(v.delay)
        v.pipe.compare.assert_not_called()
        v.output.status.set_text.assert_called_with("Cannot compare this filename. Copy the checksum instead.")

    def test_shutdown_while_queued(self):
        v = self.v
        v.picked(self.a)
        self.tool.jobs.pending[1].result(timeout=2)
        v.shutdown()
        self.tool.jobs.close()
        self.tool.jobs.worker.shutdown(wait=True)
        self.assertFalse(self.polls.pop(min(self.polls))())
        self.assertIsNone(v.output.value)
        v.pipe.close.assert_called_once()

    def test_oversize_comparison_and_late_copy(self):
        v = self.v
        v.picked(self.a)
        self.finish()
        v.expected.get_text.return_value = "字" * 44000
        v.compare()
        v.output.status.set_text.assert_called_with(m.COMPARISONS["invalid"][0])
        self.assertEqual(v.output.value, ABC)
        v.pipe.compare.assert_not_called()
        self.a.unlink()
        v.output.copy.click()
        v.output.panel.get_clipboard.assert_not_called()
        self.assertIsNone(v.output.value)


if __name__ == "__main__":
    unittest.main()
