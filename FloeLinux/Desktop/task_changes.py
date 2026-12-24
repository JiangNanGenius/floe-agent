# SPDX-License-Identifier: MPL-2.0
"""Read-only projection of this run's committed writes. No inferred history."""

import os
import stat
from typing import NamedTuple

import conversation_mode as modes
from files import DENY, parent, read_file
from library import excluded
from local_reading import visible
from store import Reject, check, digest, encode, member, text, uid
from workbench import LOCAL

LABELS = {
    "created": ("Created", "已创建"),
    "edits": ("Edited", "已编辑"),
    "match": ("Current file · matches recorded version", "当前文件 · 与记录版本一致"),
    "missing": ("File not found", "文件已丢失"),
    "changed": ("File changed since this write", "写入后文件已变化"),
    "unknown": ("No verifiable version", "没有可核验的版本"),
    "denied": ("File access unavailable", "无法访问文件"),
    "hidden": ("Preview unavailable", "无法预览"),
}


class Entry(NamedTuple):
    path: str
    kind: str
    identity: str


def records(store, db, row):
    project, grant_id = row["project"], row["grant"]
    check(modes.mode(row) == "agent" and not modes.is_ordinary(row), "notShared")
    grant = store.access(db, LOCAL, project, grant_id, workbench=True)
    check(
        grant["files"]
        and db.execute(
            "SELECT 1 FROM tasks WHERE id=? AND peer=? AND grantID=? AND project=? AND run=?",
            (uid(row["id"]), LOCAL, grant_id, project, uid(row["run"])),
        ).fetchone(),
        "notShared",
    )
    entries = {}
    # The two journals don't specify a shared chronology. Group by path, not time.
    for kind in ("created", "edits"):
        for item in row.get(kind, ()):
            try:
                path = text(item["path"], 1024)
                parts = path.split("/")
                check(
                    visible(path)
                    and all(p and p.isprintable() and "\\" not in p and not DENY.search(p) for p in parts)
                )
                excluded(db, grant, path)
                uid(item["approval"])
                member(item["after"])
                if kind == "edits":
                    member(item["before"])
                key = Entry(path, kind, digest(encode([row["id"], row["run"], grant_id, item])))
                entries[key] = item
            except (TypeError, KeyError, ValueError, Reject):
                continue
    return grant, dict(sorted(entries.items(), key=lambda pair: pair[0].path.casefold()))


def inspect_file(grant, record, *, metadata=False):
    """Check the recorded inode and content. Never show another version or a recovery copy."""
    stamp = record.get("stamp")
    if not isinstance(stamp, dict) or stamp.get("digest") != record["after"]:
        return "unknown", None
    try:
        with parent(grant, record["path"]) as (directory, leaf):

            def matches(st):
                check(
                    stat.S_ISREG(st.st_mode)
                    and st.st_nlink == 1
                    and st.st_uid == os.geteuid()
                    and st.st_dev == grant["dev"],
                    "notShared",
                )
                return stamp == dict(
                    device=st.st_dev,
                    inode=st.st_ino,
                    modified=st.st_mtime_ns,
                    changed=st.st_ctime_ns,
                    mode=stat.S_IMODE(st.st_mode),
                    digest=record["after"],
                )

            def current():
                return matches(os.stat(leaf, dir_fd=directory, follow_symlinks=False))

            if not current():
                return "changed", None
            if metadata:
                return "match", None
            data = read_file(grant, record["path"], 32768)
            if not current():
                return "changed", None
        if digest(data) != record["after"]:
            return "changed", None
        content = data.decode("utf-8-sig")
        if visible(content) != content:
            return "hidden", None
        return "match", content
    except FileNotFoundError:
        return "missing", None
    except Reject as exc:
        return ("hidden" if str(exc) == "tooLarge" else "denied"), None
    except OSError:
        return "denied", None
    except UnicodeError:
        return "hidden", None
