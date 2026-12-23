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

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Tools"), str(BASE / "Desktop")]
import floe_tools as t
from toolbox_panel import Jobs

ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"


class TestTools(unittest.TestCase):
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
