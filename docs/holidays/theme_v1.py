"""Offline reference validator for Floe theme v1. It never makes a network request."""

import argparse
import base64
import binascii
import json
import re
import struct
import unicodedata
import zlib
from pathlib import Path

from verify import luminance

LIMIT = 256 * 1024
REQUIRED = {"format", "version", "id", "name", "light", "dark", "primary", "secondary"}
IMAGES = {"ribbonPNG": (480, 72), "texturePNG": (256, 256), "badgePNG": (128, 128)}
AMBIENT = {
    "density": (1, 3),
    "speed": (50, 150),
    "wind": (-100, 100),
}
STYLES = {
    "ambient": (
        "none", "snow", "petals", "leaves", "fireflies", "confetti", "fireworks", "meteors", "hearts"
    ),
    "motion": ("none", "sway", "pulse", "drift"),
    "surface": ("soft", "outline"),
    "corners": ("round", "compact"),
    "interaction": ("none", "glow"),
}
LIMITS = {
    "x": (0, 480),
    "y": (0, 72),
    "dx": (-80, 80),
    "dy": (-36, 36),
    "size": (2, 64),
    "delay": (0, 70),
}
OPTIONAL = {"nameEn", "author", "layers", "wash", "durationMs"} | IMAGES.keys() | STYLES.keys()
OPTIONAL |= AMBIENT.keys()
ID = re.compile(r"[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)+")
SEGMENT = re.compile(r"[A-Za-z0-9._-]+")


def require(valid, message):
    if not valid:
        raise ValueError(message)


def github_raw(url):
    """Validate the original ASCII text, before any path or URL normalization."""
    match = re.fullmatch(r"https://(github\.com|raw\.githubusercontent\.com)/(.+)", url)
    require(match, "expected HTTPS GitHub URL")
    host, path = match.groups()
    repo = host == "github.com"
    if repo and path.endswith("/") and path.count("/") == 2:
        path = path[:-1]
    parts = path.split("/")
    require(all(SEGMENT.fullmatch(p) and p not in (".", "..") for p in parts), "path segment")
    if repo and len(parts) == 2:
        parts.extend(["HEAD", "floe-theme.json"])
    elif repo:
        require(len(parts) >= 5 and parts[2] == "blob", "expected blob/ref/path")
        del parts[2]
    require(len(parts) >= 4 and parts[-1].endswith((".floeTheme", ".json")), "file path")
    return "https://raw.githubusercontent.com/" + "/".join(parts)


def unique(pairs):
    obj = {}
    for k, v in pairs:
        require(k not in obj, "duplicate key")
        obj[k] = v
    return obj


def image(encoded, w, h):
    require(0 < len(encoded) <= LIMIT and len(encoded) % 4 == 0, "Base64 length")
    try:
        data = base64.b64decode(encoded, validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("invalid Base64") from None
    require(base64.b64encode(data).decode("ascii") == encoded, "noncanonical Base64")
    require(data.startswith(b"\x89PNG\r\n\x1a\n"), "PNG signature")
    pos = 8
    groups = []
    stream = bytearray()
    while pos + 12 <= len(data):
        n, kind = struct.unpack_from(">I4s", data, pos)
        pos += 8
        require(n <= len(data) - pos - 4 and re.fullmatch(rb"[A-Za-z]{4}", kind), "PNG bounds")
        chunk = data[pos : pos + n]
        crc = struct.unpack_from(">I", data, pos + n)[0]
        require(zlib.crc32(kind + chunk) == crc, "PNG checksum")
        pos += n + 4
        require(
            kind not in (b"acTL", b"fcTL", b"fdAT", b"tRNS"), "animation or invalid transparency"
        )
        require(groups or kind == b"IHDR", "first PNG chunk")
        if kind == b"IHDR":
            require(
                not groups and chunk == struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0),
                f"RGBA8 {w}x{h}",
            )
        elif kind == b"PLTE":
            require(0 < n <= 768 and not n % 3 and not stream and kind not in groups, "palette")
        elif kind == b"IDAT":
            require(kind not in groups or groups[-1] == kind, "non-contiguous IDAT")
            stream.extend(chunk)
        elif kind == b"IEND":
            require(n == 0 and pos == len(data) and stream, "IEND")
            break
        else:
            require(kind[0] & 32, "unknown critical PNG chunk")
        if not groups or kind != groups[-1]:
            groups.append(kind)
    else:
        raise ValueError("missing IEND")
    width = w * 4
    decoder = zlib.decompressobj()
    try:
        pixels = decoder.decompress(stream, (width + 1) * h + 1)
    except zlib.error:
        raise ValueError("invalid PNG data") from None
    require(
        decoder.eof and not decoder.unused_data and len(pixels) == (width + 1) * h, "PNG length"
    )
    # Undo all five filter types, bounding both the output and the two working rows.
    prior = bytearray(width)
    for i in range(0, len(pixels), width + 1):
        mode = pixels[i]
        require(mode <= 4, "PNG filter")
        row = bytearray(pixels[i + 1 : i + 1 + width])
        if mode:
            for j in range(width):
                a, b, c = row[j - 4] if j >= 4 else 0, prior[j], prior[j - 4] if j >= 4 else 0
                if mode == 4:
                    p = a + b - c
                    pred = min((a, b, c), key=lambda x, target=p: abs(target - x))
                else:
                    pred = (a, b, (a + b) // 2)[mode - 1]
                row[j] = (row[j] + pred) & 255
        prior = row
    return data


def validate(data):
    require(0 < len(data) <= LIMIT, "file must fit 256 KiB")
    try:
        obj = json.loads(data.decode("utf-8"), object_pairs_hook=unique)
    except RecursionError:
        raise ValueError("nested input") from None
    require(type(obj) is dict and REQUIRED <= obj.keys() <= REQUIRED | OPTIONAL, "fields")
    require(
        obj["format"] == "floe-theme" and type(obj["version"]) is int and obj["version"] == 1,
        "format/version",
    )
    require(
        all(
            type(v) is str
            for k, v in obj.items()
            if k not in AMBIENT and k not in {"version", "layers", "wash", "durationMs"}
        ),
        "string fields",
    )
    key = obj["id"]
    require(
        len(key) <= 64 and ID.fullmatch(key) and not key.startswith(("floe.", "builtin.")), "id"
    )
    for k in ("name", "nameEn", "author"):
        if k not in obj:
            continue
        raw = obj[k]
        require(
            not any(
                unicodedata.category(c) in ("Cc", "Cs", "Zl", "Zp")
                or ord(c) in (0x61C, 0x200E, 0x200F)
                or 0x202A <= ord(c) <= 0x202E
                or 0x2066 <= ord(c) <= 0x2069
                for c in raw
            ),
            "control character",
        )
        text = raw.strip()
        require(
            0 < len(text.encode()) <= 96
            and not re.search(r"[<>]|://|(?:javascript|data|file|vbscript):", text, re.IGNORECASE),
            "plain text",
        )
        obj[k] = text
    for k in ("light", "dark", "primary", "secondary"):
        require(re.fullmatch(r"#[a-fA-F0-9]{6}", obj[k]), "color format")
    require(1.05 / (luminance(obj["light"][1:]) + 0.05) >= 4.5, "light contrast")
    require(
        (luminance(obj["dark"][1:]) + 0.05) / (luminance("14161A") + 0.05) >= 4.5, "dark contrast"
    )
    for k, options in STYLES.items():
        if k in obj:
            require(obj[k] in options, k)

    def integer(v, bounds):
        return type(v) is int and bounds[0] <= v <= bounds[1]

    require(integer(obj.get("wash", 6), (0, 12)), "wash")
    require(integer(obj.get("durationMs", 1600), (800, 2400)), "duration")
    for field, limits in AMBIENT.items():
        if field in obj:
            require(integer(obj[field], limits), field)
    layers = obj.get("layers", [])
    require(type(layers) is list and len(layers) <= 8, "layers")
    require(not layers or obj.get("motion", "none") != "none", "layers require motion")
    for layer in layers:
        require(
            type(layer) is dict and layer.keys() == (LIMITS.keys() | {"kind", "color"}),
            "layer keys",
        )
        require(layer["kind"] in ("spark", "glow", "snow", "cloud"), "layer kind")
        require(
            type(layer["color"]) is str and re.fullmatch(r"#[0-9a-fA-F]{6}", layer["color"]),
            "layer color",
        )
        for k, bounds in LIMITS.items():
            require(integer(layer[k], bounds), k)
    for k, dims in IMAGES.items():
        if k in obj:
            image(obj[k], *dims)
    return obj


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    arg = cli.add_mutually_exclusive_group(required=True)
    arg.add_argument("--url", help="print the approved raw URL without fetching")
    arg.add_argument("--file", type=Path)
    args = cli.parse_args()
    try:
        if args.url is not None:
            print(github_raw(args.url))
        else:
            with args.file.open("rb") as f:
                validated = validate(f.read(LIMIT + 1))
            print(
                "OK",
                "user:" + validated["id"],
                "with ribbon" if "ribbonPNG" in validated else "palette only",
            )
    except (OSError, ValueError) as exc:
        cli.exit(1, f"Rejected: {exc}\n")
