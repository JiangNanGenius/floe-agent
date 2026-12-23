# SPDX-License-Identifier: MPL-2.0
"""Local owner operations. No socket methods, extra grants or model context."""

import os
import stat
from pathlib import PurePosixPath

import conversation_mode as modes
import document_preview as docs
import transcript_text as transcript
from desktop_ops import binding, details, read_attachment
from files import parent, read_file
from library import excluded
from store import Store, check, digest, text, uid
from tasks import load
from workbench import LOCAL, draft, get_task


def identity(fd):
    st = os.fstat(fd)
    return st.st_dev, st.st_ino


def limit(path):
    return docs.MAX_OFFICE if PurePosixPath(path).suffix.lower() in (".docx", ".xlsx", ".pptx") else docs.MAX_TEXT


def source(db, grant, path):
    excluded(db, grant, text(path, 1024))
    with parent(grant, path) as (fd, _):
        location = identity(fd)
        raw, version = read_file(grant, path, limit(path), versioned=True)
        with parent(grant, path) as (again, _):
            check(location == identity(again))
    return raw, (location, version, digest(raw))


def read_document(root, project, path, active):
    store = Store(root)
    with store.tx() as db:
        raw, stamp = source(db, binding(store, db, project), path)
    value = docs.preview(PurePosixPath(path).name, raw)
    check(active())
    with store.tx() as db:
        grant = binding(store, db, project)
        check(stamp == source(db, grant, path)[1])
        attachment = None
        if value["kind"] == "text" and 0 < len(raw) <= 32768:
            if not any(ord(c) < 32 and c not in "\t\n\r" for c in value["text"]):
                attachment = read_attachment(grant, path)[0]
                check(attachment["version"] == stamp[1])
        with parent(grant, path) as (folder, leaf):
            meta = os.stat(leaf, dir_fd=folder, follow_symlinks=False)
            movable = (
                stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1 and meta.st_uid == os.geteuid()
                and bool(meta.st_mode & stat.S_IWUSR) and not meta.st_mode & 0o7000
                and os.fstat(folder).st_uid == os.geteuid()
                and [meta.st_dev,meta.st_ino,meta.st_ctime_ns,meta.st_mtime_ns] == stamp[1]
            )
    return dict(content=value["text"], attachment=attachment, view=value, stamp=stamp, data=raw, movable=movable)


def matches_preview(root, project, path, stamp):
    store = Store(root)
    with store.tx() as db:
        return source(db, binding(store, db, project), path)[1] == stamp


def appended(content, excerpt):
    separator = "\n" if content and not content.endswith("\n") else ""
    return content + separator + excerpt


def append_preview(root, project, task, path, snapshot, span, saved):
    """Commit only to this conversation. The unscoped home draft is shared."""
    check(project and task and not snapshot["view"]["truncated"])
    value = snapshot["content"]
    start, end = span
    check(0 <= start < end <= len(value) and value[start:end].strip())
    result = appended(saved["content"], value[start:end])
    check(len(result.encode()) <= 16384, "tooLarge")

    store = Store(root)

    def verify(db, origin, grant):
        # Full hash checked off the GTK thread. Fence replacement or access
        # changes in the same transaction as the draft revision check.
        info = details(store, db, origin)
        check(not info["archived"] and not info.get("modelChanged") and (info["follow"] or info["canStop"]))
        excluded(db, grant, path)
        with parent(grant, path) as (fd, leaf):
            st = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
            check(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid())
            check(identity(fd) == snapshot["stamp"][0])
            check([st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns] == snapshot["stamp"][1])

    change = dict(saved, content=result, anchor=len(result), cursor=len(result), operationID=uid())
    return draft(store, project, task, change, verify=verify)


def publish(db, grant, target, directory, data, active):
    excluded(db, grant, text(target, 1024))
    with parent(grant, target) as (fd, leaf):
        check(identity(fd) == directory and os.fstat(fd).st_uid == os.geteuid())
        check(active())
        docs.save_copy(fd, leaf, data)
        check(read_file(grant, target, len(data)) == data)
    return target


def copy_document(root, project, path, snapshot, leaf, changes, active):
    src = PurePosixPath(path)
    check(leaf == PurePosixPath(leaf).name and src.suffix.lower() == PurePosixPath(leaf).suffix.lower())
    check(not snapshot["view"]["truncated"] and changes and active())
    target = str(src.with_name(leaf))
    check(path != target)
    result = docs.render_copy(src.name, snapshot["data"], changes)
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        check(source(db, grant, path)[1] == snapshot["stamp"])
        return publish(db, grant, target, snapshot["stamp"][0], result, active)


def thread(db, store, project, task, active):
    selected = get_task(store, db, task)
    check(modes.project_id(selected) == project and modes.is_ordinary(selected) == (project is None))
    grant = selected["grant"]
    first = selected.get("thread", task)
    previous, current = None, first
    turns, versions, seen = [], [], set()
    remaining = transcript.MAX_BYTES
    while current:
        check(current not in seen and active())
        if len(turns) >= transcript.MAX_TURNS:
            raise ValueError()
        t = load(db, uid(current), LOCAL, grant, local=True)
        check(
            t.get("localOnly")
            and t.get("workbench")
            and t["peer"] == LOCAL
            and t["id"] == current
            and t["grant"] == grant
            and modes.is_ordinary(t) == (project is None)
            and modes.mode(t) == modes.mode(selected)
            and t["project"] == selected["project"]
            and t.get("thread", current) == first
            and t.get("previousTask") == previous
        )
        remaining -= len(t["prompt"].encode()) + len(t["output"].encode())
        if remaining < 0:
            raise ValueError()
        status = {"blocked": "failed", "cancelling": "stopping"}.get(t["phase"], t["phase"])
        turns.append(dict(id=current, prompt=t["prompt"], answer=t["output"], status=status))
        versions.append((current, t["run"], t["version"]))
        seen.add(current)
        previous, current = current, t.get("nextTask")
    check(task in seen)
    return turns, versions


def search(root, project, task, query, active):
    store = Store(root)
    with store.tx() as db:
        turns, stamp = thread(db, store, project, task, active)
    hits = transcript.find(turns, query)
    with store.tx() as db:
        check(thread(db, store, project, task, active)[1] == stamp)
    return turns, stamp, hits


def recheck(root, project, task, stamp, active):
    store = Store(root)
    with store.tx() as db:
        check(thread(db, store, project, task, active)[1] == stamp)
    return True


def attachment(root, project, task, meta):
    store = Store(root)
    with store.tx() as db:
        t = get_task(store, db, task)
        check(t["grant"] == project and meta in t.get("attachments", []))
        grant = binding(store, db, project)
        excluded(db, grant, meta["path"])
        current, value = read_attachment(grant, meta["path"])
        check(current == meta)
        return value


def export(root, project, task, title, leaf, zh, active):
    check(leaf == PurePosixPath(leaf).name)
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        with parent(grant, leaf) as (fd, _):
            directory = identity(fd)
        turns, stamp = thread(db, store, project, task, active)
    data = transcript.export(turns, title, PurePosixPath(leaf).suffix[1:].lower(), zh)
    with store.tx() as db:
        grant = binding(store, db, project)
        check(thread(db, store, project, task, active)[1] == stamp)
        return publish(db, grant, leaf, directory, data, active), len(data)


def message(root, project, task, source, field):
    """Read exactly one visible message, including the full version of a clipped prior turn."""
    store = Store(root)
    with store.tx() as db:
        selected = get_task(store, db, task)
        check(modes.project_id(selected) == project and field in ("prompt", "answer"))
        row = selected
        for _ in range(8):
            if row["id"] == source:
                break
            check(row.get("previousTask"))
            prior = get_task(store, db, row["previousTask"])
            check(
                prior.get("nextTask") == row["id"]
                and prior["phase"] == "completed"
                and prior["project"] == selected["project"]
                and modes.project_id(prior) == project
                and modes.mode(prior) == modes.mode(selected)
                and prior.get("thread", prior["id"]) == selected.get("thread", task)
            )
            row = prior
        check(row["id"] == source)
        if field == "prompt":
            return row["prompt"]
        if source != task and row.get("plan"):
            return row["plan"] + "\n" + row["output"]
        return row["output"]
