# SPDX-License-Identifier: MPL-2.0
"""Probe validation. The desktop fixture uses software Vulkan for plumbing only."""

import json
import os
from pathlib import Path
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import floe_vk_probe as probe


class Contract(unittest.TestCase):
    def cli(self, name, code, **changes):
        run = subprocess.run([sys.executable, "-B", str(ROOT / "floe_vk_probe.py"), name],
                             capture_output=True, text=True, env=dict(os.environ, **changes), timeout=12)
        self.assertEqual(run.returncode, code, run.stderr)
        report = json.loads(run.stdout)
        self.assertFalse(report["hardware"])
        self.assertFalse(report["rendered"])
        self.assertTrue(report["error"])
        return report

    def test_usage(self):
        self.cli("invalid", 2)

    def test_hardware_checks_driver_and_device_type(self):
        self.assertTrue(probe.hardware(22, 1, "Apple M4"))
        self.assertTrue(probe.hardware(22, 3, "Apple GPU"))
        self.assertFalse(probe.hardware(22, 4, "Apple M4"))
        self.assertFalse(probe.hardware(22, 1, "llvmpipe"))
        self.assertFalse(probe.hardware(22, 1, ""))
        self.assertFalse(probe.hardware(4, 1, "Venus"))

    def test_reject_unknown_and_remote_displays(self):
        for display in ("", "some-host:1", ":5.1"):
            with patch.dict(os.environ, DISPLAY=display), probe.ExitStack() as stack:
                with self.assertRaises(probe.Failure) as error:
                    probe.Window(stack)
                self.assertEqual(error.exception.code, 69)

    def test_stale_pixels_are_rejected(self):
        window = object.__new__(probe.Window)
        with patch.object(window, "pixel", return_value=bytes(3)), \
             patch.object(time, "monotonic", side_effect=(0, 1, 4)):
            with self.assertRaisesRegex(probe.Failure, "did not match"):
                window.wait_pixels(256, 192, b"\xff\0\0")

    @unittest.skipUnless(sys.platform == "linux", "Linux IPC")
    def test_timeout_and_child_crash(self):
        for worker, code in ((lambda _: time.sleep(10), 124), (lambda _: os._exit(3), 1)):
            with patch.object(probe, "run", worker):
                result = probe.report("window")
                self.assertEqual(probe.bounded(result, 1), code)
                self.assertFalse(result["hardware"])
                self.assertTrue(result["error"])

    @unittest.skipUnless(os.environ.get("FLOE_TEST_LAVAPIPE") == "1", "Needs Mesa lavapipe and Xvfb")
    def test_lavapipe_pixel_equivalence_without_hardware_credit(self):
        self.assertEqual(self.cli("offscreen", 69, DISPLAY=":12345")["stage"], "device")
        self.assertEqual(self.cli("window", 69, DISPLAY=":12345")["stage"], "display")
        self.assertEqual(self.cli("window", 69)["stage"], "device")
        # Only the test's renderer instance admits the software driver. Don't
        # use the CLI success path or publish a hardware success for this test.
        def lavapipe_only(driver, kind, device):
            return kind == 4 and "llvmpipe" in device.lower()

        for mode, count in (("offscreen", 2), ("window", 6)):
            result = probe.report(mode)
            with patch.object(probe, "hardware", lavapipe_only), probe.ExitStack() as stack:
                window = probe.Window(stack) if mode == "window" else None
                renderer = probe.Renderer(stack, window, result)
                getattr(renderer, mode)()
            self.assertEqual(result["frames"], count)
            self.assertFalse(result["hardware"])
            self.assertEqual(result["presented"], mode == "window")
            self.assertEqual(result["resized"], mode == "window")


if __name__ == "__main__":
    unittest.main()
