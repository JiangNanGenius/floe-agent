"""Cross-client contract tests. Does not fetch any URLs."""

import base64
import json
import struct
import zlib
from pathlib import Path

from theme_v1 import LIMIT, github_raw, validate

HERE = Path(__file__).resolve().parent
vectors = json.loads((HERE / "theme-vectors.json").read_text(encoding="utf-8"))


def check(name, payload, expected):
    try:
        validate(payload)
        valid = True
    except ValueError:
        valid = False
    if expected != valid:
        raise ValueError(name)


for case in vectors["packages"]:
    check(case["case"], case["text"].encode("utf-8"), case["valid"])
for case in vectors["urls"]:
    try:
        result = github_raw(case["url"])
    except ValueError:
        result = None
    if result != case["raw"]:
        raise ValueError(case["url"])
ambient = json.loads((HERE / "ambient-vectors.json").read_text(encoding="utf-8"))
for case in ambient["packages"]:
    check(case["case"], case["text"].encode("utf-8"), case["valid"])
print(len(ambient["packages"]), "ambient packages OK")
for path in (HERE / "examples").rglob("*"):
    if path.suffix in (".json", ".floeTheme"):
        check(path.name, path.read_bytes(), True)
data = (HERE / "examples/floe-theme.json").read_bytes()
check("exact byte limit", data.ljust(LIMIT), True)
check("over byte limit", data.ljust(LIMIT + 1), False)
check("bad UTF-8", data + b"\xff", False)
print(
    len(vectors["packages"]), "packages,", len(vectors["urls"]), "URLs, examples and boundaries OK"
)

# A PNG encoder may split one zlib stream across any number of adjacent IDAT chunks.


def png_chunk(body):
    return (
        struct.pack(">I", len(body))
        + b"IDAT"
        + body
        + struct.pack(">I", zlib.crc32(b"IDAT" + body))
    )


rich = json.loads((HERE / "examples/starlit/floe-theme.json").read_bytes())
for key in ("badgePNG", "texturePNG", "ribbonPNG"):
    raw = base64.b64decode(rich[key], validate=True)
    offset = 8
    while raw[offset + 4 : offset + 8] != b"IDAT":
        offset += 12 + int.from_bytes(raw[offset : offset + 4], "big")
    size = int.from_bytes(raw[offset : offset + 4], "big")
    part = raw[offset + 8 : offset + 8 + size]
    split = raw[:offset] + png_chunk(part[:4]) + png_chunk(part[4:]) + raw[offset + 12 + size :]
    rich[key] = base64.b64encode(split).decode()
check("consecutive IDAT", json.dumps(rich).encode(), True)
print("Starlit Cove and consecutive IDAT OK")
