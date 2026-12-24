"""Create an independent annual witness from HKO month starts and USNO tables."""

import argparse
import csv
import re
from datetime import date, timedelta
from pathlib import Path

START, END = 2025, 2050
DAY = timedelta(days=1)
HEAD = (
    "year",
    "laba",
    "eve",
    "eve_lunar_day",
    "spring",
    "lantern",
    "qingming",
    "dragon_boat",
    "qixi",
    "mid_autumn",
    "double_ninth",
    "winter_solstice",
    "easter",
)
ROW = re.compile(r"^(\d+)年(\d+)月(\d+)日\s+(\S+)\s+星期.[ \t]*(\S*)[ \t]*$", re.MULTILINE)


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def annual(folder):
    lunar = {}
    solar = {}
    for y in range(START - 1, END + 1):
        raw = (folder / f"T{y}c.txt").read_text(encoding="utf-8-sig")
        entries = ROW.findall(raw)
        # Repeated whitespace must not consume the next date.
        check(len(entries) == (date(y + 1, 1, 1) - date(y, 1, 1)).days, y)
        for year, month, day, lunar_text, term in entries:
            dt = date(int(year), int(month), int(day))
            lunar[dt] = lunar_text
            if term in ("冬至", "清明"):
                check((y, term) not in solar, term)
                solar[y, term] = dt
    active = max((t, v) for t, v in lunar.items() if t.year == 2024 and v.endswith("月"))[1]
    # Validate all rows of the second HKO export where published when checked.
    for y in range(2025, 2029):
        with (folder / f"{y}.csv").open(encoding="utf-8-sig", newline="") as f:
            rows = list(csv.reader(f))[1:]
        check(len(rows) == (date(y + 1, 1, 1) - date(y, 1, 1)).days, y)
        for i, (stamp, _, _, month, day) in enumerate(rows):
            dt = date(y, 1, 1) + DAY * i
            d, mo, yy = stamp.split("-")
            check(
                int(d) == dt.day
                and int(yy) == y % 100
                and mo
                == [
                    "Jan",
                    "Feb",
                    "Mar",
                    "Apr",
                    "May",
                    "Jun",
                    "Jul",
                    "Aug",
                    "Sep",
                    "Oct",
                    "Nov",
                    "Dec",
                ][dt.month - 1],
                stamp,
            )
            if lunar[dt].endswith("月"):
                active = lunar[dt]
                check(day == "初一", dt)
            else:
                check(day == lunar[dt], dt)
            check(active == month, dt)

    def at(y, name, ordinal):
        # Match only the named non-intercalary start, independent of daily parsing.
        matches = [
            t + (ordinal - 1) * DAY
            for t, value in lunar.items()
            if value == name and (t + (ordinal - 1) * DAY).year == y
        ]
        return sorted(matches)

    def single(y, name, ordinal):
        (dt,) = at(y, name, ordinal)
        return dt

    yield HEAD
    for y in range(START, END + 1):
        page = (folder / f"easter{y}.html").read_text()
        check(f"<h3>{y}</h3>" in page, y)
        month, day = re.search(r"<td>Easter</td>\s*<td>(March|April) (\d+)</td>", page).groups()
        easter = date(y, {"March": 3, "April": 4}[month], int(day))
        check(easter.weekday() == 6, easter)
        spring = single(y, "正月", 1)
        eve = spring - DAY

        def md(dt):
            return dt.strftime("%m%d")

        yield (
            y,
            "|".join(map(md, at(y, "十二月", 8))),
            md(eve),
            {"廿九": 29, "三十": 30}[lunar[eve]],
            md(spring),
            md(single(y, "正月", 15)),
            md(solar[y, "清明"]),
            md(single(y, "五月", 5)),
            md(single(y, "七月", 7)),
            md(single(y, "八月", 15)),
            md(single(y, "九月", 9)),
            md(solar[y, "冬至"]),
            md(easter),
        )


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("sources", type=Path)
    cli.add_argument("output", type=Path)
    args = cli.parse_args()
    with args.output.open("w", encoding="utf-8", newline="") as f:
        csv.writer(f, lineterminator="\n").writerows(annual(args.sources))
