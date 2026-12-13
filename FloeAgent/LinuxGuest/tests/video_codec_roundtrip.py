#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real codec integration test. Run with floe-codec, ffmpeg and ffprobe on PATH."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile


WIDTH, HEIGHT = 320, 240
PIXELS = WIDTH * HEIGHT
FRAME = PIXELS * 3 // 2
LEVELS = (40, 120, 208)


def invoke(backend, codec, command, source, output, *options, failure=None):
    run = subprocess.run([
        "floe-codec", command, "--codec", codec, "--backend", backend, "--input", source,
        "--output", output, "--width", str(WIDTH), "--height", str(HEIGHT), "--json", *options
    ], capture_output=True, timeout=35)
    if failure:
        assert run.returncode != 0 and failure in run.stderr, run.stderr
        return
    assert run.returncode == 0, run.stderr
    report = json.loads(run.stderr.splitlines()[-1])
    assert report["ok"] and report["bytes_out"] == output.stat().st_size > 0, report
    assert report["backend"] == backend and report["codec"] == codec, report
    count = report["frames_out" if command == "decode" else
                   ("packets_out" if backend == "native" else "chunks_out")]
    if backend == "native":
        assert count == report["hardware_outputs"] + report["native_software_outputs"], report
    return report


def verify_frames(payload, levels):
    assert len(payload) == FRAME * len(levels), len(payload)
    for i, level in enumerate(levels):
        y = payload[i * FRAME:i * FRAME + PIXELS]
        assert max(abs(v - level) for v in y) <= 24


def roundtrip(folder, backend, codec):
    source = folder / "in.nv12"
    raw = folder / ("coded." + codec)
    decoded = folder / "decoded.nv12"
    source.write_bytes(b"".join(bytes([y]) * PIXELS + bytes([128]) * (PIXELS // 2) for y in LEVELS))
    encode = invoke(backend, codec, "encode", source, raw)
    decode = invoke(backend, codec, "decode", raw, decoded)
    verify_frames(decoded.read_bytes(), LEVELS)
    probe = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-count_frames",
        "-show_entries", "stream=codec_name,width,height,nb_read_frames", "-of", "json", raw
    ], timeout=15))["streams"]
    assert len(probe) == 1
    stream = probe[0]
    assert (stream["codec_name"], stream["width"], stream["height"], int(stream["nb_read_frames"])) == (
        codec, WIDTH, HEIGHT, len(LEVELS))
    verify_frames(subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", raw, "-pix_fmt", "nv12", "-f", "rawvideo", "-"
    ], timeout=15), LEVELS)
    invoke(backend, codec, "decode", raw, decoded, "--limit", "1")
    verify_frames(decoded.read_bytes(), LEVELS[:1])

    # No remux above. Removing AUDs deliberately creates an ambiguous legacy file.
    aud = rb"\x00\x00\x00?\x01" + (rb"\x09." if codec == "h264" else rb"\x46\x01.")
    units = re.split(aud, raw.read_bytes(), flags=re.DOTALL)
    assert len(units) == 1 + len(LEVELS) and units[0] == b""
    raw.write_bytes(units[1])
    invoke(backend, codec, "decode", raw, decoded)
    verify_frames(decoded.read_bytes(), LEVELS[:1])
    raw.write_bytes(b"".join(units))
    invoke(backend, codec, "decode", raw, decoded, failure=b"without an AUD boundary")
    raw.write_bytes(b"\x00\x00\x01")
    invoke(backend, codec, "decode", raw, decoded, failure=b"cannot frame input")
    source.write_bytes(source.read_bytes()[:-1])
    invoke(backend, codec, "encode", source, raw, failure=b"truncated NV12 input")
    print(json.dumps({"encode": encode, "decode": decode, "ffmpegVerified": True}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", choices=["native", "v4l2"], default="native")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as scratch:
        for codec in ("h264", "hevc"):
            roundtrip(Path(scratch), args.backend, codec)
