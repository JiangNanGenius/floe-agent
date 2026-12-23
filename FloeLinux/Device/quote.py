# SPDX-License-Identifier: MPL-2.0
"""Read-only local quote preparation. Documents are data, never instructions."""

import csv
import os
import re
import stat
from decimal import Decimal
from pathlib import Path

from files import DENY, parent, read_file
from store import check, digest, text

SKIP = {
    "vendor",
    "build",
    "dist",
    "node_modules",
    "venv",
    "__pycache__",
    "deriveddata",
    "pods",
    "target",
    "credentials",
    "private",
    "floe sync conflicts",
    "mounts",
    "network",
}
SUFFIXES = {".md", ".txt", ".csv"}
MAX_FILE = 256 * 1024


def safe(name):
    return (
        name
        and len(name.encode("utf-8", errors="replace")) <= 255
        and name.isprintable()
        and ":" not in name
        and not name.endswith((" ", "."))
        and not name.casefold().startswith(("id_dsa", "id_ecdsa"))
        and not name.casefold().endswith(".keystore")
        and not DENY.search(name)
        and name.casefold() not in SKIP
        and not name.startswith("~")
        and "\\" not in name
    )


def scan_path(folder):
    if text(folder, 1024) == ".":
        return ""
    check(folder.count("/") < 64 and all(safe(part) for part in folder.split("/")), "notShared")
    return folder + "/"


def identity(grant, folder):
    with parent(grant, scan_path(folder) + "scan") as (fd, _):
        st = os.fstat(fd)
        return st.st_dev, st.st_ino


def snapshot(grant, folder, binding, checkpoint):
    """Inspect direct children only. Never follow links or read unsupported files."""
    prefix = scan_path(folder)
    docs = {}
    versions = {}
    total = 0
    checkpoint()
    with parent(grant, prefix + "scan") as (fd, _), os.scandir(fd) as entries:
        before = os.fstat(fd)
        check((before.st_dev, before.st_ino) == binding, "notShared")
        for i, entry in enumerate(entries):
            check(i < 4000, "tooLarge")
            name = entry.name
            if not safe(name) or Path(name).suffix.lower() not in SUFFIXES:
                continue
            st = entry.stat(follow_symlinks=False)
            if not (
                stat.S_ISREG(st.st_mode)
                and st.st_nlink == 1
                and st.st_uid == os.geteuid()
                and st.st_dev == grant["dev"]
            ):
                continue
            checkpoint()
            check(len(versions) < 500, "tooLarge")
            data, version = read_file(grant, prefix + name, MAX_FILE, versioned=True)
            check(version[:3] == [st.st_dev, st.st_ino, st.st_ctime_ns], "conflict")
            versions[name] = st.st_ctime_ns
            total += len(data)
            check(total <= 4 * 1024 * 1024, "tooLarge")
            try:
                value = data.decode("utf-8-sig")
            except UnicodeError:
                continue
            if value.strip() and not any(ord(c) < 32 and c not in "\n\t\r" for c in value):
                docs[name] = (digest(data), value)
        # Individual in-place writes do not update the directory timestamp.
        for name, ctime in versions.items():
            check(os.stat(name, dir_fd=fd, follow_symlinks=False).st_ctime_ns == ctime, "conflict")
        check(before.st_ctime_ns == os.fstat(fd).st_ctime_ns, "conflict")
    return docs


def plain(s):
    # Do not embed remote images, HTML, links or terminal controls in a draft.
    return (
        "".join(c if c.isprintable() else " " for c in s)
        .strip()
        .translate(
            str.maketrans(
                {
                    "[": "［",
                    "]": "］",
                    "<": "＜",
                    ">": "＞",
                    "`": "｀",
                    "|": "｜",
                    "\\": "＼",
                    "*": "＊",
                    "_": "＿",
                }
            )
        )
    )


def priced_rows(lines):
    names = (
        ("项目", "品名", "名称", "item", "product", "description"),
        ("数量", "qty", "quantity"),
        ("单价", "unit price", "price"),
    )
    columns = None
    rows = []
    needs_review = False
    for line in lines:
        if not columns:
            sep = "|" if "|" in line else "\t" if "\t" in line else ","
        try:
            raw = line.strip("|") if sep == "|" else line
            cells = [c.strip() for c in next(csv.reader([raw], delimiter=sep, strict=True))]
        except csv.Error:
            needs_review = True
            columns = None
            continue
        if not columns:
            matches = [[i for i, v in enumerate(cells) if v.casefold() in group] for group in names]
            if all(len(group) == 1 for group in matches):
                columns = [group[0] for group in matches]
                width = len(cells)
            continue
        if sep == "|" and all(re.fullmatch(r":?-+:?", c) for c in cells):
            continue
        if len(cells) != width:
            needs_review = True
            continue
        item, qty, price = (cells[i] for i in columns)
        if not plain(item) or not all(re.fullmatch(r"[0-9]{1,10}(?:\.[0-9]{1,4})?", x) for x in (qty, price)):
            needs_review = True
            continue
        if len(rows) == 20:
            needs_review = True
            break
        rows.append(f"{plain(item)[:240]} · {qty} × {price} = {Decimal(qty) * Decimal(price):f}")
    return rows, needs_review or not rows


def render(docs, kind):
    parts = [
        "报价草稿 / Quote draft" if kind == "quote" else "项目简报 / Project brief",
        "待核对，未发送 / For review, not sent",
    ]
    for name, (_, value) in sorted(docs.items()):
        lines = [line.strip() for line in value.splitlines() if line.strip()]
        parts += ["", plain(name)]
        if kind == "quote":
            rows, needs_review = priced_rows(lines)
            parts.extend("- " + r for r in rows)
            if needs_review:
                parts.append("请核对品项、数量和价格 / Check items, quantities and prices")
        parts.extend("    " + plain(line[:240]) for line in lines[:12])
        if len(lines) > 12 or any(len(line) > 240 for line in lines[:12]):
            parts.append("（节选 / Excerpt）")
    data = "\n".join(parts).encode()
    if len(data) > 8192:
        return data[:8100].decode("utf-8", "ignore") + "\n（节选，请核对原件 / Excerpt, check originals）"
    return data.decode()
