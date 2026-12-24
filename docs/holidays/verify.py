"""Offline verifier independent of generate.py. Optionally compare a packaged copy."""

import argparse
import calendar
import csv
import json
import xml.etree.ElementTree as ET
from datetime import date, timedelta
from hashlib import sha256
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1] / "FloeHolidays"
FILES = ("dates.csv", "fixed.csv", "ornaments.png")
FIXED = [
    ("0101", 0),
    ("0214", 5),
    ("0308", 6),
    ("0501", 9),
    ("0601", 11),
    ("0910", 24),
    ("1001", 16),
    ("1031", 18),
    ("1224", 21),
    ("1225", 22),
    ("1231", 23),
]
KEYS = [
    "new_year",
    "laba",
    "lunar_eve",
    "spring_festival",
    "lantern",
    "valentine",
    "womens_day",
    "qingming",
    "easter",
    "labour",
    "mothers_day",
    "childrens_day",
    "dragon_boat",
    "fathers_day",
    "qixi",
    "mid_autumn",
    "national_day",
    "double_ninth",
    "halloween",
    "thanksgiving",
    "winter_solstice",
    "christmas_eve",
    "christmas",
    "new_year_eve",
    "teachers_day",
]
# Independent ordering. A smaller index breaks ties within each priority tier.
ORDER = [7, 1, 2, 3, 4, 12, 14, 15, 17, 20, 0, 5, 6, 8, 9, 10, 11, 13, 16, 18, 19, 21, 22, 23, 24]


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def table(name):
    with (HERE / name).open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))


def exact(path, pairs):
    expected = "".join(f"{k},{v}\n" for k, v in pairs).encode("ascii")
    actual = path.read_bytes()
    if actual != expected:
        from itertools import zip_longest

        for n, (a, b) in enumerate(
            zip_longest(actual.splitlines(True), expected.splitlines(True)), 1
        ):
            require(a == b, f"{path.name} row {n} got {str(a)[:45]}, expected {b}")
        raise ValueError(path.name)
    print(path.name, len(pairs), sha256(actual).hexdigest())


def check_dates(root, end):
    names = table("names.csv")
    require([(int(n["index"]), n["id"]) for n in names] == list(enumerate(KEYS)), "index names")
    require(all(n["en"] and n["zh_CN"] for n in names), "translation")
    exact(root / "fixed.csv", FIXED)
    expected = {}
    annual = [r for r in table("annual.csv") if int(r["year"]) <= end]
    require([int(r["year"]) for r in annual] == list(range(2025, end + 1)), "year coverage")
    for row in annual:
        y = int(row["year"])

        def civil(key, y=y):
            return date(y, int(key[:2]), int(key[2:]))

        def add(t, i, y=y):
            require(t.year == y and i not in expected.setdefault(t, []), (t, i))
            expected[t].append(i)

        for key, i in FIXED:
            add(civil(key), i)
        for key in row["laba"].split("|"):
            if key:
                add(civil(key), 1)
        for key, i in [
            ("eve", 2),
            ("lantern", 4),
            ("qingming", 7),
            ("easter", 8),
            ("dragon_boat", 12),
            ("qixi", 14),
            ("mid_autumn", 15),
            ("double_ninth", 17),
            ("winter_solstice", 20),
        ]:
            add(civil(row[key]), i)
        spring = civil(row["spring"])
        require(civil(row["eve"]) + timedelta(days=1) == spring, y)
        require(row["eve_lunar_day"] in ("29", "30"), y)
        require(spring + timedelta(days=14) == civil(row["lantern"]), y)
        for offset in range(3):
            add(spring + timedelta(days=offset), 3)
        for month, weekday, nth, i in [(5, 6, 2, 10), (6, 6, 3, 13), (11, 3, 4, 19)]:
            matches = [
                d
                for d in calendar.Calendar().itermonthdates(y, month)
                if d.month == month and d.weekday() == weekday
            ]
            add(matches[nth - 1], i)
    winners, conflicts, vectors = [], [], []
    for t in sorted(expected):
        key = t.strftime("%Y%m%d")
        ids = sorted(expected[t], key=ORDER.index)
        winners.append((key, ids[0]))
        conflicts.extend((key, ids[0], i) for i in ids[1:])
        vectors.extend(
            (key, i, "fixed" if (key[4:], i) in FIXED else "moving", int(i == ids[0])) for i in ids
        )
    exact(root / "dates.csv", winners)
    require(
        conflicts
        == [
            (r["date"], int(r["winner"]), int(r["suppressed"]))
            for r in table("conflicts.csv")
            if int(r["date"][:4]) <= end
        ],
        "conflict ledger",
    )
    require(
        vectors
        == [
            (r["date"], int(r["index"]), r["kind"], int(r["selected"]))
            for r in table("vectors.csv")
            if int(r["date"][:4]) <= end
        ],
        "test vectors",
    )
    for r in table("leap-skips.csv"):
        require((r["date"], int(r["index"])) not in winners, r)
    print(len(vectors), "candidate events,", len(conflicts), "conflicts, verified through", end)


def check_art(source):
    meta = json.loads((HERE / "art/index.json").read_text(encoding="utf-8"))
    data = (source / "ornaments.png").read_bytes()
    require(
        meta["file"] == "ornaments.png" and sha256(data).hexdigest() == meta["sha256"], "PNG digest"
    )
    require(meta["pixels"] == [640, 640] and meta["mode"] == "RGBA", "atlas metadata")
    require(
        data[:8] == bytes.fromhex("89504e470d0a1a0a")
        and data[12:26] == b"IHDR" + bytes.fromhex("00000280000002800806"),
        "expected 640x640 RGBA PNG",
    )
    svg = ET.parse(HERE / "art/ornaments.svg").getroot()
    groups = [g for g in svg if g.get("id", "").startswith("tile-")]
    require(len(groups) == len(meta["tiles"]) == len(KEYS), "tile count")
    for i, (item, node) in enumerate(zip(meta["tiles"], groups)):
        x, y = 128 * (i % 5), 128 * (i // 5)
        require(
            item["index"] == i and item["key"] == KEYS[i] and item["rect"] == [x, y, 128, 128], i
        )
        require(
            node.get("id") == f"tile-{i:02d}-{KEYS[i]}"
            and node.get("transform") == f"translate({x} {y})",
            i,
        )
        lft, top, rgt, bot = item["bbox_local_xyxy_exclusive"]
        pads = [lft, top, 128 - rgt, 128 - bot]
        require(lft < rgt and top < bot and item["padding_ltrb"] == pads and min(pads) >= 6, i)
    print("approved atlas", len(data), meta["sha256"])


def compare(source, target):
    for folder in [source, target]:
        require(folder.is_dir(), f"expected directory {folder}")
        require(
            {p.name for p in folder.iterdir()} == set(FILES),
            f"expected exactly {FILES} in {folder}",
        )
    for name in FILES:
        a = (source / name).read_bytes()
        b = (target / name).read_bytes()
        require(a and a == b, f"missing bytes or content differs in {name}")
        if name.endswith(".png"):
            require(a.startswith(b"\x89PNG\r\n\x1a\n"), "expected PNG signature")
        print("match", name, len(a), sha256(a).hexdigest())


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("--source", type=Path, default=ROOT)
    cli.add_argument("--end", type=int, choices=(2036, 2050), default=2050)
    cli.add_argument(
        "--mirror",
        "--target",
        type=Path,
        action="append",
        default=[],
        help="require all three production files, with byte-for-byte equality",
    )
    args = cli.parse_args()
    check_dates(args.source, args.end)
    if args.source.resolve() == ROOT.resolve() or args.mirror or (args.source / FILES[-1]).exists():
        check_art(args.source)
    for target in args.mirror:
        compare(args.source, target)
