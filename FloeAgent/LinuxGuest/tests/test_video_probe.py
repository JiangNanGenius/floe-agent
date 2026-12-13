# SPDX-License-Identifier: MPL-2.0
"""Contract checks only. Real codecs are exercised in video_codec_roundtrip.py."""
import json
from pathlib import Path
import runpy
import subprocess
import unittest
from unittest.mock import patch


PROBE = Path(__file__).resolve().parents[1] / "acceleration/video/floe-video-probe"
probe = runpy.run_path(str(PROBE))["probe"]


class VideoProbeTests(unittest.TestCase):
    def check_report(self, backend="native", hw=(3, 3), bad_frame=False, omit_counts=False):
        def run(args, **kwargs):
            command = args[1]
            target = Path(args[args.index("--output") + 1])
            sample = target.parent / "in.nv12"
            if command == "encode":
                target.write_bytes(b"fixture")
                count = "packets_out" if backend == "native" else "chunks_out"
            else:
                data = sample.read_bytes()
                target.write_bytes(bytes(len(data)) if bad_frame else data)
                count = "frames_out"
            receipt = {"command": command, "backend": backend, "codec": "h264",
                       count: 3, "bytes_out": target.stat().st_size, "ok": True}
            if backend == "native" and not omit_counts:
                hardware = hw[0 if command == "encode" else 1]
                receipt.update(hardware_outputs=hardware, native_software_outputs=3 - hardware)
            return subprocess.CompletedProcess(args, 0, stderr=json.dumps(receipt).encode())

        with patch("shutil.which", return_value="floe-codec"), patch("subprocess.run", side_effect=run):
            return probe(backend)

    def test_both_directions_required(self):
        success = self.check_report()
        self.assertTrue(success["ok"] and success["hardware"])
        self.assertEqual(success["hardwareOutputs"], 6)
        mixed = self.check_report(hw=(3, 0))
        self.assertTrue(mixed["ok"])
        self.assertFalse(mixed["hardware"])
        self.assertEqual(mixed["softwareOutputs"], 3)
        v4l2 = self.check_report(backend="v4l2")
        self.assertTrue(v4l2["ok"])
        self.assertFalse(v4l2["hardware"])
        self.assertIsNone(v4l2["hardwareOutputs"])

    def test_bad_frame_and_missing_receipt(self):
        for report, error in [(self.check_report(bad_frame=True), "frame_content"),
                              (self.check_report(omit_counts=True), "invalid_receipt")]:
            self.assertFalse(report["ok"] or report["hardware"])
            self.assertEqual(report["error"], error)


if __name__ == "__main__":
    unittest.main()
