#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Offline, synthetic data only. No GTK display or device required."""

import os
import random
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Tools"), str(BASE / "Desktop")]
import floe_tools as t
from toolbox_panel import Catalog, Jobs, Toolbox

ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"


class TestTools(unittest.TestCase):
    def directory(self, query, *, zh=False, qr=False):
        ui = Mock()
        ui.tr = lambda en, cn: cn if zh else en
        ui.gtk.SearchEntry.return_value.get_text.return_value = query
        with patch.object(t, "has_qr", return_value=qr), patch("toolbox_panel.Toolbox") as tool:
            tool.return_value.panels = list(range(5 + qr))
            catalog = Catalog(Mock(), ui)
            for item in ui.button.call_args_list:
                item.args[1]()
            return [call.args[0] for call in tool.return_value.selector.set_selected.call_args_list]

    def test_directory_converter(self):
        for query, zh in ((" Unit converter ", False), ("units", False), ("长", True), ("长度", True), ("单位换算", True)):
            with self.subTest(query=query):
                self.assertEqual(self.directory(query, zh=zh), [1])
        self.assertEqual(self.directory("calculator"), [0])
        self.assertEqual(self.directory("计算与换算", zh=True), [0])

    def test_directory_available_tools(self):
        for zh in (True, False):
            for qr in (True, False):
                with self.subTest(zh=zh, qr=qr):
                    visible = [4, 2, 3, 5, 0] if qr else [4, 2, 3, 0]
                    quick = [0, 5, 2, 4] if qr else [0, 2, 4]
                    self.assertEqual(self.directory("", zh=zh, qr=qr), quick + visible)
                    group = "实用工具" if zh else "Utilities"
                    self.assertEqual(self.directory(group, zh=zh, qr=qr), visible)
                    self.assertEqual(self.directory("qr", zh=zh, qr=qr), [5] if qr else [])
                    self.assertEqual(self.directory("terminal", zh=zh, qr=qr), [])
        for query, index in (("hash", 4), ("Encoding", 3), ("JSON", 2), ("Calculator", 0)):
            self.assertEqual(self.directory(query, zh=True), [index])

    def test_calc(self):
        for expr, result in [
            ("2+3*4", "14"),
            ("2^3^2", "512"),
            ("-2^2", "-4"),
            ("2^-2", "0.25"),
            ("sin(30)", "0.5"),
            ("asin(1)", "90"),
            ("sqrt(4)×3÷2", "3"),
            ("2e-2+3E1", "30.02"),
        ]:
            self.assertEqual(t.calculate(expr), result)
        self.assertEqual(t.calculate("sin(π/2)", True), "1")
        for bad in (
            "",
            "1/0",
            "tan(90)",
            "(" * 80 + "2" + ")" * 80,
            "1e999",
            "exp(800)",
            "sqrt(-5)",
            "'abc'",
            "2**3",
            "2+" * 1000,
        ):
            with self.assertRaises(t.Problem):
                t.calculate(bad)

    def test_convert(self):
        self.assertEqual(t.convert(t.calculate("2+3*4"), "h", "min"), "840")
        self.assertEqual(len(t.UNITS), 9)
        for value, a, b, result in [
            ("1.5", "h", "min", "90"),
            ("1", "MiB", "B", "1048576"),
            ("1", "MB", "B", "1000000"),
            ("32", "°F", "°C", "0"),
            ("1", "m²", "cm²", "10000"),
            ("1", "atm", "Pa", "101325"),
            ("1", "kg", "g", "1000"),
            ("1", "L", "mL", "1000"),
            ("1", "ft", "in", "12"),
            ("36", "km/h", "m/s", "10"),
        ]:
            self.assertEqual(t.convert(value, a, b), result)
        for bad in [
            ("-1", "K", "°C"),
            ("", "h", "s"),
            ("3", "MB", "s"),
            ("nan", "h", "s"),
            ("1e1000", "m", "cm"),
        ]:
            with self.assertRaises(t.Problem):
                t.convert(*bad)

    def text_page(self, encoding):
        panel = Toolbox.__new__(Toolbox)
        panel.ui = Mock()
        panel.ui.tr = lambda en, zh: en

        def button(*args, **kwargs):
            control = Mock()
            control.set_sensitive.side_effect = lambda flag: setattr(control.get_sensitive, "return_value", flag)
            return control

        panel.ui.button.side_effect = button
        panel.index = 3 if encoding else 2
        panel.panels = [Mock() for _ in range(4)]
        panel.interrupt = {}
        panel.jobs = Mock()
        panel.jobs.run.side_effect = lambda work, done: done(work(), None)
        src, dst, picker = Mock(), Mock(), Mock()
        src.get_bounds.return_value = ()
        with patch("toolbox_panel.editor", side_effect=[src, dst]), patch("toolbox_panel.dropdown", return_value=picker):
            panel.text(panel.index, encoding)
        changed = src.connect.call_args_list[0].args[1]
        selected = picker.connect.call_args.args[1]

        def edit(text):
            src.get_text.return_value = text
            changed(src)

        def select(index):
            picker.get_selected.return_value = index
            selected(picker)

        src.set_text.side_effect = edit
        picker.set_selected.side_effect = select
        commands = {call.args[0]: call.args[1] for call in panel.ui.button.call_args_list}
        return src, dst, picker, commands

    def test_use_output_and_undo(self):
        for mode, inverse in [(0, 1), (1, 0), (2, 3), (3, 2)]:
            with self.subTest(mode=mode):
                src, dst, picker, actions = self.text_page(True)
                original = ["中文 + 42\n验收", "5Lit5paH", " \n+ / 🧭 ", "%E4%B8%AD%20%2B"][mode]
                src.set_text(original)
                picker.set_selected(mode)
                actions["Run"]()
                converted = dst.set_text.call_args.args[0]
                self.assertTrue(converted)
                actions["Use as input"]()
                self.assertEqual(src.get_text(), converted)
                self.assertEqual(picker.get_selected(), inverse)
                actions["Run"]()
                dst.set_text.assert_called_with(original)
                actions["Undo"]()
                self.assertEqual(src.get_text(), original)
                self.assertEqual(picker.get_selected(), mode)
                dst.set_text.assert_called_with("")

    def test_reuse_full_result_within_editor_byte_limit(self):
        for encoding, mode, raw, operation, fits in [
            (False, 1, '[ "' + '中' * 17000 + '" ]', "compact", True),
            (False, 0, '{"a":"' + 'x' * (256 * 1024 - 13) + '"}', "pretty", True),
            (False, 0, '{"a":"' + 'x' * (256 * 1024 - 12) + '"}', "pretty", False),
            (True, 0, " " * 12289, "base64-encode", True),
            (True, 2, "中" * 30000, "url-encode", False),
        ]:
            with self.subTest(operation=operation, fits=fits):
                src, dst, picker, actions = self.text_page(encoding)
                src.set_text(raw)
                picker.set_selected(mode)
                actions["Run"]()
                full = t.transform(raw, operation)
                self.assertNotEqual(dst.set_text.call_args.args[0], full)
                actions["Use as input"]()
                self.assertEqual(src.get_text(), full if fits else raw)
                actions["Undo"]()
                self.assertEqual(src.get_text(), raw)
                self.assertEqual(picker.get_selected(), mode)

    def test_undo_cannot_erase_later_input(self):
        for encoding, mode, original in [(True, 0, "   "), (True, 2, "中文"), (False, 1, '{"a": 1}')]:
            with self.subTest(encoding=encoding, mode=mode):
                src, dst, picker, actions = self.text_page(encoding)
                src.set_text(original)
                picker.set_selected(mode)
                actions["Run"]()
                actions["Use as input"]()
                replacement = src.get_text()
                self.assertNotEqual(replacement, original)
                src.set_text("edited")
                src.set_text(replacement)
                # Fire the old callback even if the button is now disabled.
                actions["Undo"]()
                self.assertEqual(src.get_text(), replacement)
                dst.set_text.assert_called_with("")

    def test_json(self):
        source = '{"乙": [1.234567890123456789, 12345678901234567890, "\\\\q", true, null], "a": -0}'
        self.assertEqual(
            t.transform(t.transform(source, "sort"), "compact"),
            '{"a":-0,"乙":[1.234567890123456789,12345678901234567890,"\\\\q",true,null]}',
        )
        with self.assertRaisesRegex(t.Problem, "Line 3, column 1"):
            t.transform('{\n "中文":1,\n}', "pretty")
        for bad in (
            '{"a":1,"a":2}',
            "NaN",
            "null!",
            "[" * 129 + "0" + "]" * 129,
            '"\u0000"',
            r'"\ud800"',
            "1" * (t.MIB + 1),
        ):
            with self.assertRaises(t.Problem):
                t.transform(bad, "pretty")
        self.assertEqual(t.transform("[1]", "pretty"), "[\n  1\n]")
        bomb = "[" * 100 + "0," * 45000 + "0" + "]" * 100
        with self.assertRaisesRegex(t.Problem, "large"):
            t.transform(bomb, "pretty")

    def test_encoding(self):
        source = "中文+\n"
        for op in ["url", "base64"]:
            encoded = t.transform(source, op + "-encode")
            self.assertEqual(t.transform(encoded, op + "-decode"), source)
        self.assertEqual(t.transform(source, "url-encode"), "%E4%B8%AD%E6%96%87%2B%0A")
        self.assertEqual(t.transform("+", "url-decode"), "+")
        for op, text in [
            ("url", "%zz"),
            ("url", "%ff"),
            ("base64", "%%%"),
            ("base64", "/w=="),
            ("base64", "AA=="),
        ]:
            with self.assertRaises(t.Problem):
                t.transform(text, op + "-decode")

    def test_checksum(self):
        with tempfile.TemporaryDirectory() as root:
            p = Path(root) / "a b.txt"
            p.write_bytes(b"abc")
            for d in [
                ABC.upper(),
                f"{ABC} *a b.txt",
                f"SHA256 (a b.txt) = {ABC}",
                f"{'0' * 64}  other\n{ABC}  ./a b.txt\n",
            ]:
                self.assertEqual(t.checksum(p, d), (ABC, True))
            self.assertEqual(t.checksum(p, "0" * 64), (ABC, False))
            self.assertEqual(t.checksum(p), (ABC, None))
            for d, reason in [
                ("broken", "Invalid"),
                (f"{ABC}  other", "not listed"),
                (f"{ABC}  a/a b.txt\n{'0' * 64}  b/a b.txt", "Ambiguous"),
            ]:
                with self.assertRaisesRegex(t.Problem, reason):
                    t.checksum(p, d)
            link = Path(root) / "link"
            link.symlink_to(p)
            with self.assertRaises(t.Problem):
                t.checksum(link)
            with self.assertRaises(t.Problem):
                t.checksum(root)

    def test_cancel_and_file_change(self):
        with tempfile.TemporaryDirectory() as root:
            p = Path(root) / "sample"
            with p.open("wb") as f:
                f.truncate(4 * 1024**3)
            event = threading.Event()
            progress = []

            def cancel(count, total):
                progress.append((count, total))
                event.set()

            with self.assertRaisesRegex(t.Problem, "Cancelled"):
                t.checksum(p, cancel=event, progress=cancel)
            self.assertEqual(progress, [(t.MIB, 4 * 1024**3)])
            p.write_bytes(b"abc")
            with self.assertRaisesRegex(t.Problem, "changed"):
                t.checksum(p, progress=lambda *_: p.write_bytes(b"modified"))
            p.write_bytes(b"abc")
            self.assertEqual(t.checksum(p), (ABC, None))

    def test_drop_late_completion(self):
        polls, seen = [], []
        jobs = Jobs(lambda ms, poll: polls.append(poll))
        self.addCleanup(jobs.close)
        gate = threading.Event()

        def submit(n):
            jobs.run(lambda *_: n if gate.wait(1) else -1, lambda v, e: seen.append(v))

        for i in range(100):
            submit(i)
        gate.set()
        jobs.pending[1].result(timeout=2)
        for poll in polls:
            self.assertFalse(poll())
        self.assertEqual(seen, [99])
        submit(101)
        jobs.pending[1].result(timeout=2)
        jobs.close()
        self.assertFalse(polls[-1]())
        self.assertEqual(seen, [99])

    def test_bad_input(self):
        rng = random.Random(21)
        for _ in range(3000):
            text = "".join(rng.choices("23()-+*/^ eπsinx.{}[],%", k=rng.randrange(40)))
            for operation in (
                t.calculate,
                lambda x: t.transform(x, "sort"),
                lambda x: t.transform(x, "url-decode"),
            ):
                try:
                    operation(text)
                except t.Problem:
                    pass

    def test_qr_availability(self):
        result = subprocess.run(
            [sys.executable, "-IB", str(BASE / "Tools/floe_tools.py"), "--help"],
            capture_output=True,
            check=True,
        )
        self.assertEqual(b"qr" in result.stdout, t.has_qr())
        if not t.has_qr():
            with self.assertRaises(t.Problem):
                t.qr_png("sample")

    @unittest.skipUnless(
        t.has_qr() and Path("/usr/bin/zbarimg").is_file(), "requires system qrencode and independent zbarimg"
    )
    def test_qr_png(self):
        with tempfile.TemporaryDirectory() as root:
            text = "中文 +\nLinux 工具箱"
            self.assertEqual(t.qr_png(text), t.qr_png(text, "M", 8))
            for level in "LMQH":
                p = Path(root) / (level + ".png")
                result = subprocess.run(
                    [
                        sys.executable,
                        "-IB",
                        str(BASE / "Tools/floe_tools.py"),
                        "qr",
                        "--level",
                        level,
                        "--output",
                        str(p),
                    ],
                    input=text.encode(),
                    capture_output=True,
                    timeout=15,
                )
                self.assertEqual(result.returncode, 0)
                self.assertFalse(result.stdout or result.stderr)
                png = p.read_bytes()
                self.assertEqual(p.stat().st_mode & 0o777, 0o600)
                decoded = subprocess.run(
                    ["/usr/bin/zbarimg", "-q", "--raw", "-Sbinary", str(p)], capture_output=True, timeout=10
                )
                self.assertEqual(decoded.returncode, 0)
                self.assertTrue(decoded.stdout == text.encode())
                with self.assertRaisesRegex(t.Problem, "new filename"):
                    t.save_png(p, t.qr_png("second"))
                self.assertEqual(p.read_bytes(), png)
            for data, level, scale in [
                ("", "H", 8),
                ("a", "H", 0),
                ("a", "G", 8),
                ("大" * 342, "L", 1),
                ("a" * 1024, "H", 64),
            ]:
                with self.assertRaises(t.Problem):
                    t.qr_png(data, level, scale)

    def test_cli(self):
        def run(data, *args):
            return subprocess.run(
                [sys.executable, "-IB", str(BASE / "Tools/floe_tools.py"), *args],
                input=data,
                capture_output=True,
                timeout=5,
            )

        self.assertEqual(run(b"2+3*4", "calc").stdout, b"14\n")
        self.assertEqual(run(b"1.5", "convert", "h", "min").stdout, b"90\n")
        bad = run('{\n"中文":\n}'.encode(), "text", "pretty")
        self.assertEqual((bad.returncode, bad.stdout), (2, b""))
        self.assertIn(b"Line 3", bad.stderr)
        self.assertEqual(run(b"\xff", "text", "pretty").returncode, 2)
        with tempfile.TemporaryDirectory() as root:
            p = Path(root) / "abc"
            p.write_bytes(b"abc")
            for d, code in [(b"", 2), (b"0" * 64, 1), (ABC.encode(), 0)]:
                self.assertEqual(run(d, "sha256", str(p), "--check").returncode, code)


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
