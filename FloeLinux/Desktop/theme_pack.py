# SPDX-License-Identifier: MPL-2.0
"""Strict data-only Floe themes. The import worker receives no device or account state."""

import base64
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import time
import unicodedata
import zlib

LIMIT = 256 * 1024
FIELDS = {"format", "version", "id", "name", "light", "dark", "primary", "secondary"}
OPTIONAL = {"nameEn", "author", "ribbonPNG", "texturePNG", "badgePNG", "wash", "surface",
            "corners", "motion", "durationMs", "interaction", "layers", "ambient", "density", "speed", "wind"}
RAW = "raw.githubusercontent.com"


def require(ok):
    if not ok:
        raise ValueError("invalid theme")


def github(url):
    require(isinstance(url, str) and len(url) <= 2048)
    match = re.fullmatch(r"https://(github\.com|raw\.githubusercontent\.com)/([A-Za-z0-9._/-]+)", url)
    require(match)
    host, path = match.groups()
    parts = path.split("/")
    if host == "github.com" and len(parts) == 3 and not parts[2]:
        parts.pop()
    require(all(part not in ("", ".", "..") for part in parts))
    if host == "github.com":
        if len(parts) == 2:
            parts.extend(["HEAD", "floe-theme.json"])
        else:
            require(len(parts) >= 5 and parts.pop(2) == "blob")
    require(len(parts) >= 4 and parts[-1].endswith((".floeTheme", ".json")))
    return f"https://{RAW}/" + "/".join(parts)


def download(url):
    # Reuse the static reader's public-address checks, pinned sockaddr and default TLS.
    import public_page

    path = github(url).removeprefix(f"https://{RAW}")
    connection = public_page.Connection(RAW, timeout=5)
    try:
        connection.request("GET", path, headers={"Accept-Encoding": "identity", "Connection": "close"})
        with connection.getresponse() as response:
            require(response.status == 200 and response.getheader("Content-Encoding", "identity").lower() == "identity")
            require(response.length is None or 0 <= response.length <= LIMIT)
            body = response.read(LIMIT + 1)
            require(len(body) <= LIMIT and not response.length)
            return body
    finally:
        connection.close()


def fetch(url, cancel):
    # Enforce a whole-request deadline including DNS and slow responses. No URL on argv.
    require(not cancel.is_set())
    address = github(url)
    with subprocess.Popen([sys.executable, "-IB", str(Path(__file__).resolve())],
                          env={"LANG": "C.UTF-8"}, cwd="/", stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as worker:
        end = time.monotonic() + 12
        pending = address.encode("ascii")
        try:
            while not cancel.is_set() and time.monotonic() < end:
                try:
                    out, _ = worker.communicate(pending, timeout=.12)
                except subprocess.TimeoutExpired:
                    pending = None
                    continue
                require(not cancel.is_set() and worker.returncode == 0 and len(out) <= LIMIT)
                return out
            raise ValueError("cancelled")
        finally:
            if worker.poll() is None:
                worker.kill()
                worker.communicate()


def local(path):
    path = Path(path)
    require(path.is_absolute() and path.suffix.lower() in (".floetheme", ".json"))
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), "rb") as src:
        st = os.fstat(src.fileno())
        require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= LIMIT)
        raw = src.read(LIMIT + 1)
        require(len(raw) == st.st_size and os.fstat(src.fileno()).st_ctime_ns == st.st_ctime_ns)
        return raw


def png(encoded, width, height):
    require(0 < len(encoded) <= LIMIT)
    raw = base64.b64decode(encoded, validate=True)
    require(base64.b64encode(raw).decode("ascii") == encoded and raw[:8] == b"\x89PNG\r\n\x1a\n")
    # Validate the complete image stream. Never pass embedded metadata to the image loader.
    data = bytearray()
    clean = bytearray(raw[:8])
    at = 8
    ended = palette = False
    while at + 12 <= len(raw):
        size = int.from_bytes(raw[at:at + 4], "big")
        end = at + 12 + size
        require(end <= len(raw))
        tag = raw[at + 4:at + 8]
        body = raw[at + 8:end - 4]
        require(re.fullmatch(rb"[a-zA-Z]{4}", tag))
        require(zlib.crc32(tag + body) == int.from_bytes(raw[end - 4:end], "big"))
        if at == 8:
            require(tag == b"IHDR" and body == struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
        elif tag == b"IDAT":
            require(not ended)
            data.extend(body)
        elif tag == b"IEND":
            require(end == len(raw) and not size and data)
            decoder = zlib.decompressobj()
            stride = width * 4 + 1
            try:
                rows = decoder.decompress(data, height * stride + 1)
            except zlib.error:
                raise ValueError("invalid PNG stream") from None
            require(decoder.eof and not decoder.unused_data and len(rows) == height * stride)
            require(all(value <= 4 for value in rows[::stride]))
            clean.extend(raw[at:end])
            return bytes(clean)
        else:
            require((tag[0] & 32 or tag == b"PLTE") and tag not in (b"acTL", b"fcTL", b"fdAT", b"tRNS"))
            if tag == b"PLTE":
                require(not data and not palette and 0 < size <= 768 and not size % 3)
                palette = True
            ended = bool(data)
            at = end
            continue
        clean.extend(raw[at:end])
        at = end
    raise ValueError("incomplete PNG")


def contrast(color, surface):
    def luminance(rgb):
        components = [n / 255 for n in bytes.fromhex(rgb)]
        return sum(weight * (c / 12.92 if c <= .04045 else ((c + .055) / 1.055) ** 2.4)
                   for weight, c in zip((.2126, .7152, .0722), components))

    lo, hi = sorted([luminance(color), luminance(surface)])
    return (hi + .05) / (lo + .05)


def parse(raw):
    from theme_catalog import Theme
    from theme_ambient import NAMES

    def unique(pairs):
        require(len(dict(pairs)) == len(pairs))
        return dict(pairs)

    require(0 < len(raw) <= LIMIT)
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    require(type(value) is dict and FIELDS <= value.keys() <= FIELDS | OPTIONAL)
    require(type(value["version"]) is int and value["version"] == 1 and value["format"] == "floe-theme")
    def integer(n, low, high):
        require(type(n) is int and low <= n <= high)
        return n

    def choice(k, *options):
        result = value.get(k, options[0])
        require(result in options)
        return result

    require(all(type(v) is str for k, v in value.items() if k not in {"version", "durationMs", "wash", "layers", "density", "speed", "wind"}))
    motion = choice("motion", "none", "sway", "pulse", "drift")
    layers = value.get("layers", [])
    require(type(layers) is list and len(layers) <= 8 and (not layers or motion != "none"))
    effects = []
    for layer in layers:
        keys = ("kind", "x", "y", "dx", "dy", "size", "delay", "color")
        require(type(layer) is dict and layer.keys() == set(keys))
        require(layer["kind"] in ("spark", "glow", "snow", "cloud"))
        require(type(layer["color"]) is str and re.fullmatch("#[a-fA-F0-9]{6}", layer["color"]))
        for key, bounds in zip(keys[1:-1], ((0,480), (0,72), (-80,80), (-36,36), (2,64), (0,70))):
            integer(layer[key], *bounds)
        effects.append(tuple(layer[key] for key in keys))
    key = value["id"]
    require(len(key) <= 64 and not key.startswith(("floe.", "builtin.")))
    require(re.fullmatch(r"[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)+", key))
    for name in ("name", "nameEn", "author"):
        if name in value:
            source = value[name]
            require(all(unicodedata.category(c) not in ("Cc", "Cs", "Zl", "Zp")
                        and ord(c) not in (0x61C, 0x200E, 0x200F) and not 0x202A <= ord(c) <= 0x202E
                        and not 0x2066 <= ord(c) <= 0x2069 for c in source))
            require(0 < len(source.strip().encode()) <= 96)
            require(not re.search(r"[<>]|://|(?:javascript|vbscript|data|file):", source, re.I))
            value[name] = source.strip()
    palette = []
    for k in ("light", "dark", "primary", "secondary"):
        require(re.fullmatch("#[a-fA-F0-9]{6}", value[k]))
        palette.append(value[k][1:].upper())
    require(contrast(palette[0], "FFFFFF") >= 4.5 and contrast(palette[1], "14161A") >= 4.5)
    def image(name, width, height):
        return png(value[name], width, height) if name in value else None

    return Theme("user:" + key, value["name"], value.get("nameEn", value["name"]),
                 (*palette, motion), artwork=image("ribbonPNG", 480, 72), author=value.get("author", ""),
                 badge=image("badgePNG", 128, 128), texture=image("texturePNG", 256, 256),
                 wash=integer(value.get("wash", 6), 0, 12), duration=integer(value.get("durationMs", 1600), 800, 2400),
                 surface=choice("surface", "soft", "outline"), corners=choice("corners", "round", "compact"),
                 interaction=choice("interaction", "none", "glow"), layers=tuple(effects),
                 ambient=choice("ambient", *tuple(NAMES)[1:]), density=integer(value.get("density", 2), 1, 3),
                 speed=integer(value.get("speed", 100), 50, 150), wind=integer(value.get("wind", 15), -100, 100))


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    try:
        sys.stdout.buffer.write(download(sys.stdin.buffer.read(2049).decode("ascii")))
    except Exception:
        sys.exit(1)
