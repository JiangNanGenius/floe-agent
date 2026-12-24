"""Rebuild a review copy from the trusted SVG. Requires CairoSVG and Pillow."""

import argparse
import io
import re
from hashlib import sha256
from pathlib import Path

import cairosvg
from PIL import Image

HERE = Path(__file__).resolve().parent


def render(path):
    svg = (HERE / "ribbons.svg").read_text(encoding="utf-8")
    head, rows = svg.split("</defs>", 1)
    head = head.replace('height="2088"', 'height="72"').replace("0 0 480 2088", "0 0 480 72")
    frames = rows.strip().splitlines()[:-1]
    if len(frames) != 29:
        raise ValueError("Expected 29 row groups")
    sheet = Image.new("RGBA", (480, 2088))
    for i, group in enumerate(frames):
        match = re.fullmatch(
            r'<g id="s(\d+)-[a-z_]+" transform="translate\(0 (\d+)\)">(.*)</g>', group
        )
        if not match or int(match[1]) != i or int(match[2]) != 72 * i:
            raise ValueError(f"Invalid group {i}")
        frame = head + "</defs>" + match[3] + "</svg>"
        png = cairosvg.svg2png(bytestring=frame.encode(), output_width=1920, output_height=288)
        with Image.open(io.BytesIO(png)) as src:
            tile = src.convert("RGBa").resize((480, 72), Image.Resampling.LANCZOS).convert("RGBA")
            sheet.paste(tile, (0, 72 * i))
    with path.open("xb") as f:
        sheet.save(f, format="PNG", compress_level=9)
    digest = sha256(path.read_bytes()).hexdigest()
    print(digest)
    if digest != (HERE / "ribbons.sha256").read_text().split()[0]:
        raise SystemExit("Raster differs. Check the renderer versions and review before use.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    render(parser.parse_args().output)
