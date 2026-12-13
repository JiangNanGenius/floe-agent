#!/bin/sh
# Real guest regression: write to the project workspace, drain, and decode
# the exact encoder output with no intermediate repackaging.
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 NEW_OUTPUT_DIRECTORY" >&2
    exit 2
fi
out=$1
if [ -e "$out" ]; then
    echo "output already exists: $out" >&2
    exit 2
fi
mkdir "$out"
python3 - "$out/input.nv12" <<'PY'
import sys
pixels = 160 * 96
with open(sys.argv[1], "wb") as output:
    for y in (40, 120, 208):
        output.write(bytes([y]) * pixels + bytes([128]) * (pixels // 2))
PY
floe-codec encode --codec h264 --input "$out/input.nv12" --output "$out/output.h264" \
    --width 160 --height 96 --limit 3 --backend v4l2 --json 2> "$out/codec.json"
test -s "$out/output.h264"
floe-codec decode --codec h264 --input "$out/output.h264" --output "$out/decoded.nv12" \
    --width 160 --height 96 --limit 3 --backend v4l2 --json 2> "$out/decode.json"
ffprobe -v error -select_streams v:0 -count_frames \
    -show_entries stream=codec_name,width,height,nb_read_frames -of json \
    "$out/output.h264" > "$out/ffprobe.json"
python3 - "$out/codec.json" "$out/ffprobe.json" "$out" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[3])
with open(sys.argv[1]) as source:
    codec = json.load(source)
with open(sys.argv[2]) as source:
    streams = json.load(source)["streams"]
assert codec["ok"] and codec["bytes_out"] > 0
assert codec["chunks_out"] == 3 and codec["bytes_out"] == (root / "output.h264").stat().st_size
decoded = json.loads((root / "decode.json").read_text())
assert decoded["ok"] and decoded["frames_out"] == 3
frames = (root / "decoded.nv12").read_bytes()
pixels = 160 * 96
size = pixels * 3 // 2
assert len(frames) == decoded["bytes_out"] == 3 * size
for i, y in enumerate((40, 120, 208)):
    assert all(abs(v - y) <= 24 for v in frames[i * size:i * size + pixels:257])
assert len(streams) == 1
assert (streams[0]["codec_name"], streams[0]["width"], streams[0]["height"],
        int(streams[0]["nb_read_frames"])) == ("h264", 160, 96, 3)
print("PASS: V4L2 H.264 workspace output, exit status and frame count")
PY
