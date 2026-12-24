"""Build offline civil-date vectors from archived official data, Python 3.9+."""

import argparse
import csv
from collections import defaultdict
from datetime import date, datetime, timedelta
from pathlib import Path

START = 2025
DAY = timedelta(days=1)
FIXED = {
    "0101": 0,
    "0214": 5,
    "0308": 6,
    "0501": 9,
    "0601": 11,
    "0910": 24,
    "1001": 16,
    "1031": 18,
    "1224": 21,
    "1225": 22,
    "1231": 23,
}
LUNAR = {
    (12, 8): 1,
    (1, 1): 3,
    (1, 2): 3,
    (1, 3): 3,
    (1, 15): 4,
    (5, 5): 12,
    (7, 7): 14,
    (8, 15): 15,
    (9, 9): 17,
}
SOLAR = {"清明": 7, "冬至": 20}
MONTHS = ["正", "二", "三", "四", "五", "六", "七", "八", "九", "十", "十一", "十二"]
DAYS = [
    "初一",
    "初二",
    "初三",
    "初四",
    "初五",
    "初六",
    "初七",
    "初八",
    "初九",
    "初十",
    "十一",
    "十二",
    "十三",
    "十四",
    "十五",
    "十六",
    "十七",
    "十八",
    "十九",
    "二十",
    "廿一",
    "廿二",
    "廿三",
    "廿四",
    "廿五",
    "廿六",
    "廿七",
    "廿八",
    "廿九",
    "三十",
]


def rank(i):
    return (0 if i == 7 else 1 if i in (1, 2, 3, 4, 12, 14, 15, 17, 20) else 2, i)


def easter(year):
    # Gregorian computus (Meeus/Jones/Butcher), all divisions integral.
    a = year % 19
    b, c = divmod(year, 100)
    d, e = divmod(b, 4)
    f = (b + 8) // 25
    g = (b - f + 1) // 3
    h = (19 * a + b - d - g + 15) % 30
    i, k = divmod(c, 4)
    l = (32 + 2 * e + 2 * i - h - k) % 7
    m = (a + 11 * h + 22 * l) // 451
    mo, day = divmod(h + l - 7 * m + 114, 31)
    return date(year, mo, day + 1)


def nth(year, month, weekday, n):
    first = date(year, month, 1)
    return first + DAY * ((weekday - first.weekday()) % 7 + 7 * (n - 1))


def rows(source, end):
    last = None
    for year in range(START - 1, end + 1):
        expected = date(year, 1, 1)
        count = 0
        lines = (source / f"T{year}c.txt").read_text(encoding="utf-8-sig").splitlines()
        for line in lines[3:]:
            if not line.strip():
                continue
            ds, x, w, *solar = line.split()
            dt = datetime.strptime(ds, "%Y年%m月%d日").date()
            if dt != expected or w != "星期" + "一二三四五六日"[dt.weekday()] or len(solar) > 1:
                raise ValueError(line)
            expected += DAY
            count += bool(solar)
            if x.endswith("月"):
                m = MONTHS.index(x.strip("閏月")) + 1
                leap = x.startswith("閏")
                day = 1
                if last and (
                    last[1] not in (29, 30)
                    or (m != last[0] or last[2] if leap else m != last[0] % 12 + 1)
                ):
                    raise ValueError(line)
            else:
                if not last:  # The first calendar is context for January 2025.
                    continue
                day = DAYS.index(x) + 1
                if day != last[1] + 1:
                    raise ValueError(line)
            last = m, day, leap
            if year >= START:
                yield dt, m, day, leap, solar[0] if solar else ""
        if expected != date(year + 1, 1, 1) or count != 24:
            raise ValueError(f"Incomplete year {year}")


def write(dest, seq):
    with dest.open("w", encoding="utf-8", newline="") as f:
        csv.writer(f, lineterminator="\n").writerows(seq)


def generate(source, end, out):
    if not START <= end <= 2050:
        raise ValueError("Supported end year is 2025–2050")
    if out.name == "FloeHolidays":
        raise ValueError("Build in scratch space, then copy only dates.csv and fixed.csv.")
    out.mkdir(exist_ok=True, parents=True)
    events = defaultdict(set)
    leap_skips = []
    for y in range(START, end + 1):
        for key, i in FIXED.items():
            events[date(y, int(key[:2]), int(key[2:]))].add(i)
        for dt, i in (
            (easter(y), 8),
            (nth(y, 5, 6, 2), 10),
            (nth(y, 6, 6, 3), 13),
            (nth(y, 11, 3, 4), 19),
        ):
            events[dt].add(i)
    for dt, m, d, leap, term in rows(source, end):
        if term in SOLAR:
            events[dt].add(SOLAR[term])
        if (m, d) not in LUNAR:
            continue
        i = LUNAR[m, d]
        if leap:
            leap_skips.append((dt.strftime("%Y%m%d"), i, m, d))
            continue
        events[dt].add(i)
        if (m, d) == (1, 1):
            events[dt - DAY].add(2)
    winners = []
    all_entries = []
    collisions = []
    for dt in sorted(events):
        key = dt.strftime("%Y%m%d")
        ids = sorted(events[dt], key=rank)
        winners.append((key, ids[0]))
        all_entries.extend((key, i) for i in ids)
        collisions.extend((key, ids[0], i) for i in ids[1:])
    write(out / "dates.csv", winners)
    write(out / "fixed.csv", sorted(FIXED.items()))
    write(out / "conflicts.csv", [("date", "winner", "suppressed"), *collisions])
    selected = set(winners)
    write(
        out / "vectors.csv",
        [
            ("date", "index", "kind", "selected"),
            *(
                (k, i, "fixed" if i in FIXED.values() else "moving", int((k, i) in selected))
                for k, i in all_entries
            ),
        ],
    )
    write(out / "leap-skips.csv", [("date", "index", "leap_month", "lunar_day"), *leap_skips])
    print(
        START,
        end,
        len(winners),
        "days",
        len(all_entries),
        "events",
        len(collisions),
        "conflicts",
        len(leap_skips),
        "leap skips",
    )


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("--end", type=int, default=2050)
    cli.add_argument("--sources", type=Path, required=True)
    cli.add_argument("--out", type=Path, required=True)
    a = cli.parse_args()
    generate(a.sources, a.end, a.out)
