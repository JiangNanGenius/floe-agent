"""Check the sample or a new three-site CSV. No third-party dependencies."""
import csv
import sys
from pathlib import Path

source = Path(sys.argv[1] if len(sys.argv) > 1 else "sites.csv")
expected = {"A": "West", "B": "East", "C": "East"}
seen = set()
groups = {"East": [], "West": []}
with source.open(encoding="utf-8-sig", newline="") as stream:
    for line, row in enumerate(csv.DictReader(stream), 2):
        name, district = row["name"], row["district"]
        if name in seen or name not in expected or expected[name] != district:
            raise SystemExit(f"Check site or district on line {line}")
        if not (row["value"] or "").isdecimal():
            raise SystemExit(f"Expected a nonnegative integer on line {line}")
        seen.add(name)
        groups[district].append(int(row["value"]))
if seen != set(expected):
    raise SystemExit(f"Missing sites: {sorted(set(expected) - seen)}")
for district, values in groups.items():
    print(district, len(values), sum(values), sum(values) / len(values))
print("Total", sum(map(sum, groups.values())))
