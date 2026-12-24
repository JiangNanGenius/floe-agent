#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Compare the shared holiday resources, Android mirror and optional signed Full APK."""
import argparse
from hashlib import sha256
from pathlib import Path
from zipfile import ZipFile

ANDROID = Path(__file__).resolve().parents[1]
MIRROR = ANDROID / "app/src/main/assets/holidays"
PREFIX = "assets/holidays/"
FILES = ("colors.csv", "dates.csv", "fixed.csv", "ornaments.png", "ribbons.png")


def verify(source, apk=None):
    for directory in (source, MIRROR):
        if sorted(p.name for p in directory.iterdir()) != list(FILES):
            raise SystemExit(f"Unexpected holiday resource set in {directory}")
    expected = {}
    for name in FILES:
        data = (source / name).read_bytes()
        if not data or data != (MIRROR / name).read_bytes():
            raise SystemExit(f"Holiday resource mismatch: {name}")
        expected[PREFIX + name] = data
        print(name, len(data), sha256(data).hexdigest())
    if apk is not None:
        with ZipFile(apk) as archive:
            paths = sorted(p for p in archive.namelist() if p.startswith(PREFIX))
            if paths != sorted(expected):
                raise SystemExit("Unexpected, missing or duplicate holiday asset in APK")
            for path in paths:
                if (archive.getinfo(path).file_size != len(expected[path])
                        or archive.read(path) != expected[path]):
                    raise SystemExit(f"APK asset mismatch: {path}")
        print("Full APK matches all five holiday assets")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ANDROID.parent / "FloeHolidays")
    parser.add_argument("--apk", type=Path)
    args = parser.parse_args()
    verify(args.source, args.apk)
