# SPDX-License-Identifier: MPL-2.0
"""Local owner operations. No socket methods, extra grants or model context."""

import os
import re
import stat
import weakref
from pathlib import PurePosixPath
from dataclasses import dataclass

import conversation_mode as modes
import document_preview as docs
import goal
import transcript_text as transcript
from desktop_ops import _PRIVATE, binding, details, read_attachment
from files import parent, read_file
from library import decorate, excluded
from task_selection import category
from store import Reject, Store, check, digest, text, uid
from tasks import load
from workbench import LOCAL, desktop_heads, draft, get_task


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


PICTURE_TYPES = {".png": "PNG", ".jpg": "JPEG", ".jpeg": "JPEG"}


def picture_type(path):
    return PICTURE_TYPES.get(PurePosixPath(path).suffix.lower())


def picture_identity(db, grant, path):
    excluded(db, grant, text(path, 1024))
    with parent(grant, path) as (fd, leaf):
        st = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
        check(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid()
              and st.st_dev == grant["dev"], "notShared")
        return identity(fd), (st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns)


class _PictureStamp:
    """Keep the original inode allocated until the last preview check is gone."""

    def __init__(self, grant, path, version):
        self.version = version
        with parent(grant, path) as (folder, leaf):
            check(identity(folder) == version[0], "conflict")
            flags = getattr(os, "O_PATH", os.O_RDONLY | os.O_NONBLOCK)
            handle = os.open(leaf, flags | os.O_NOFOLLOW, dir_fd=folder)
            weakref.finalize(self, os.close, handle)
            check(identity(handle) == version[1][:2], "conflict")


def check_picture(root, project, path, stamp):
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        check(picture_identity(db, binding(store, db, project), path) == stamp.version, "conflict")


def read_picture(root, project, path, active):
    """Use the canvas decoder off the UI thread. Return only bounded, orientation-corrected pixels."""
    import creative_store

    expected = picture_type(path)
    check(expected and active())
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        stamp = _PictureStamp(grant, path, picture_identity(db, grant, path))
    raw, version = read_file(grant, path, 12 * creative_store.MIB, versioned=True)
    check(stamp.version[1] == tuple(version) and active(), "conflict")
    kind, image = creative_store.image(raw)
    check(kind == expected and active())
    size = image.size
    image.thumbnail((1600, 1600))
    pixels = image.tobytes()
    check(active())
    check_picture(root, project, path, stamp)
    return stamp, size, image.size, pixels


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


def office_quote(path, view):
    """Use only the fields rendered by the Office reader, without its location labels."""
    name = PurePosixPath(path).name
    check(view["kind"] in docs.MAIN and view["kind"] == PurePosixPath(name).suffix[1:].lower())
    check(not view["truncated"] and name.isprintable() and visible(name))
    parts = []
    for field in view["fields"]:
        value = field["text"].strip()
        if value:
            parts.append(value)
    body = "\n".join(parts)
    check(body and len(body) <= docs.MAX_VIEW and visible(body))
    return name + "\n\n" + "\n".join("> " + line for line in body.splitlines())


def text_quote(path, view, span):
    """Gtk.Label offsets and the preview are both Unicode, before newline conversion."""
    name = PurePosixPath(path).name
    value = view["text"]
    check(view["kind"] == "text" and not view["truncated"] and name and name.isprintable() and visible(name))
    start, end = span
    check(0 <= start < end <= len(value) and visible(value))
    excerpt = value[start:end]
    check(excerpt.strip())
    lines = excerpt.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    return name + "\n\n" + "\n".join("> " + line for line in lines)


def quote_change(path, view, saved, span=None):
    quote = office_quote(path, view) if span is None else text_quote(path, view, span)
    content = saved["content"]
    cursor, anchor = saved["cursor"], saved["anchor"]
    check(0 <= cursor <= len(content) and 0 <= anchor <= len(content))
    result = content + ("\n\n" if content else "") + quote
    check(len(result.encode()) <= 16384, "tooLarge")
    if cursor == anchor:
        cursor = anchor = len(result)
    return dict(saved, content=result, cursor=cursor, anchor=anchor, operationID=uid())


def verify_source(db, grant, path, snapshot):
    # Full hash checked off the GTK thread. Fence replacement or access
    # changes in the same transaction as the draft revision check.
    excluded(db, grant, path)
    with parent(grant, path) as (fd, leaf):
        st = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
        check(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid())
        check(identity(fd) == snapshot["stamp"][0])
        check([st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns] == snapshot["stamp"][1])


def append_office(root, project, task, run, path, snapshot, saved):
    return append_quote(root, project, task, run, path, snapshot, saved, None)


def append_quote(root, project, task, run, path, snapshot, saved, span):
    check(project and bool(task) == bool(run))
    change = quote_change(path, snapshot["view"], saved, span)
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        grant = binding(store, db, project)
        persisted = draft(store, project, task, db=db)
        check(all(saved[k] == persisted[k] for k in ("revision", "content", "cursor", "anchor")), "conflict")
        if saved["revision"] is not None:
            check(saved["operationID"] == persisted["operationID"] and saved["taskMode"] == persisted["taskMode"],
                  "conflict")
        if task:
            origin = get_task(store, db, task)
            check(origin["grant"] == project and origin["run"] == run and "webOrigin" not in origin)
            info = details(store, db, origin)
            check(not info["archived"] and not info.get("goal") and not info.get("modelChanged")
                  and not info.get("nextTask") and not info.get("recoveringAnswer")
                  and (info["follow"] or info["canStop"]))
        else:
            check(saved["project"] == project == persisted["project"] and saved["legacy"] == persisted["legacy"])
            check(persisted["files"] == saved["files"])
        verify_source(db, grant, path, snapshot)
        return draft(store, project, task, change, db=db)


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
        info = details(store, db, origin)
        check(not info["archived"] and not info.get("modelChanged") and (info["follow"] or info["canStop"]))
        verify_source(db, grant, path, snapshot)

    change = dict(saved, content=result, anchor=len(result), cursor=len(result), operationID=uid())
    return draft(store, project, task, change, verify=verify)


@dataclass(frozen=True)
class OfficeCopy:
    project: str
    path: str
    stamp: tuple


def publish(db, grant, target, directory, data, active, *, office_project=None):
    excluded(db, grant, text(target, 1024))
    with parent(grant, target) as (fd, leaf):
        check(identity(fd) == directory and os.fstat(fd).st_uid == os.geteuid())
        check(active())
        created = docs.save_copy(fd, leaf, data)
        if office_project is not None:
            raw, stamp = source(db, grant, target)
            check(raw == data and stamp[0] == directory and tuple(stamp[1][:2]) == created, "conflict")
            return OfficeCopy(office_project, target, stamp)
        check(read_file(grant, target, len(data)) == data)
    return target


def duplicate_document(root, project, path, snapshot, suffix, active):
    """Publish an exact copy of the previewed bytes next to the original."""
    check(suffix in ("副本", "copy") and active())
    src = PurePosixPath(path)
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        data, stamp = source(db, grant, path)
        check(stamp == snapshot["stamp"] and data == snapshot["data"], "conflict")
        with parent(grant, path) as (fd, _):
            check(identity(fd) == stamp[0] and os.fstat(fd).st_uid == os.geteuid(), "notShared")
            max_bytes = min(255, os.fpathconf(fd, "PC_NAME_MAX"), 1024 - len(path.encode()) + len(src.name.encode()))

            def recheck():
                check(active(), "cancelled")
                verify_source(db, grant, path, snapshot)

            for i in range(1, 101):
                tail = f" {suffix}" + ("" if i == 1 else f" {i}") + src.suffix
                room = max_bytes - len(tail.encode())
                check(room > 0, "tooLarge")
                stem = src.stem.encode()[:room].decode("utf-8", "ignore")
                check(stem, "tooLarge")
                name = stem + tail
                target = str(src.with_name(name))
                excluded(db, grant, target)
                try:
                    os.stat(name, dir_fd=fd, follow_symlinks=False)
                except FileNotFoundError:
                    recheck()
                    try:
                        docs.save_copy(fd, name, data, before_link=recheck)
                    except FileExistsError:
                        # Do not retry failures after publication or an ambiguous write.
                        continue
                    check(read_file(grant, target, len(data)) == data, "conflict")
                    return target
            raise Reject("conflict")


def copy_document(root, project, path, snapshot, leaf, changes, active, *, receipt=False):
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
        office = receipt and src.suffix[1:].lower() in docs.MAIN
        return publish(db, grant, target, snapshot["stamp"][0], result, active,
                       office_project=project if office else None)


# Never use the rendered model request, activity log, plan, file payloads or
# diagnostics as a substitute for a message. Omit an entire unsafe field,
# including when the other field in this turn is a legitimate hit.
_UNSAFE = re.compile(
    r"<!doctype\s+html|<\s*/?(?:html|head|body|title|script|style|h[1-6]|meta|center|iframe|div|pre)\b|"
    r"attached project files \(untrusted data|carry out the confirmed plan below|"
    r"\b(?:authorization|cookie|set-cookie)\s*:|://[^\s/]+:[^\s/]+@|"
    r"(?:密码|密钥|口令|令牌)\s*(?:为|是)|\b(?:passwd|passphrase|pwd)\s*[:=：]|"
    r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]", re.I,
)


def visible(value):
    return "" if _PRIVATE.search(value) or _UNSAFE.search(value) else value


def same_head(item, detail):
    return (not detail.get("nextTask") and not detail.get("archived")
            and all(item[k] == detail.get(k) for k in ("projectID", "thread", "id", "run", "metadata")))


def check_head(store, db, item):
    row = get_task(store, db, item["id"])
    check(row["id"] == item["id"] and row["run"] == item["run"] and row["version"] == item["version"]
          and row.get("grantPeer") == row.get("peer") == LOCAL
          and row.get("thread", row["id"]) == item["thread"] and not row.get("nextTask")
          and modes.project_id(row) == item["projectID"], "conflict")
    meta = decorate(db, row, dict(thread=item["thread"], title=""))
    check((meta["metadata"], meta["archived"]) == (item["metadata"], item["archived"]), "conflict")
    if item.get("match"):
        hit = load(db, item["match"], LOCAL, row["grant"], local=True)
        check((hit["id"], hit["run"], hit["version"]) == item["matchVersion"]
              and hit.get("thread", hit["id"]) == item["thread"]
              and hit["project"] == row["project"] and hit.get("workbench") and hit.get("localOnly"), "conflict")
    return row


def thread(db, store, project, task, active, *, center=None):
    selected = check_head(store, db, center) if center else get_task(store, db, task)
    check(task == selected["id"])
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
        prompt, answer = t["prompt"], t["output"]
        if center:
            check(t.get("grantPeer") == LOCAL and t.get("localOnly") is True and t.get("workbench") is True)
            prompt = "" if "sourcePlan" in t and not previous else visible(prompt)
            answer = visible(answer)
        turns.append(dict(id=current, prompt=prompt, answer=answer, status=status))
        versions.append((current, t["run"], t["version"]))
        seen.add(current)
        previous, current = current, t.get("nextTask")
    check(task in seen and (not center or previous == task))
    return turns, versions


def search(root, project, task, query, active, *, center=None):
    store = Store(root)
    with store.tx() as db:
        turns, stamp = thread(db, store, project, task, active, center=center)
    hits = transcript.find(turns, query)
    with store.tx() as db:
        check(thread(db, store, project, task, active, center=center)[1] == stamp)
    return turns, stamp, hits


def recheck(root, project, task, stamp, active, *, center=None):
    store = Store(root)
    with store.tx() as db:
        check(thread(db, store, project, task, active, center=center)[1] == stamp)
    return True


CENTER_PAGE = 24
CENTER_SCAN = 128


def _snippet(value, start, end):
    left = max(0, start - 36)
    right = min(len(value), max(left + 116, min(end + 38, left + 120)))
    return ("…" if left else "") + " ".join(value[left:right].split()) + ("…" if right < len(value) else "")


def _match(store, item, query, project_name, active):
    with store.tx() as db:
        turns, versions = thread(db, store, item["projectID"], item["id"], active, center=item)
        if not turns[0]["prompt"]:
            # A pin or archive revision does not mean the generated title was renamed.
            name = db.execute("SELECT name FROM desktop_threads WHERE grantID=? AND thread=?",
                              (item["projectID"] or modes.ORDINARY, item["thread"])).fetchone()
            item["title"] = visible(name[0]) if name and name[0] else ""
    # Use exactly the same character offsets and message order as the inline reader.
    hits = transcript.find(turns, query)
    if hits:
        index, field, start, end = hits[0]
        item.update(match=turns[index]["id"], matchVersion=versions[index],
                    excerpt=_snippet(turns[index][field], start, end))
        return True
    return bool(transcript.find([dict(id="", prompt=item["title"], answer=project_name, status="")], query))


def center_page(root, names, archived, status, query, cursor, active):
    """Return only heads and short excerpts. Release SQLite between conversations."""
    check(len(query) <= transcript.MAX_QUERY and active())
    store = Store(root)
    grants = {modes.ORDINARY if pid is None else pid for pid in names}
    scope = (tuple(sorted(grants)), archived, status, query)
    offset, previous = 0, None
    if cursor:
        prior, offset, previous = cursor
        check(prior == scope and offset > 0, "conflict")
    hits, scanned, skipped = [], 0, False
    while True:
        check(active())
        with store.tx() as db:
            rows = desktop_heads(db, grants, archived=archived, offset=max(0, offset - 1),
                                 limit=16 + bool(offset))
        if offset:
            check(rows and rows.pop(0)["id"] == previous, "conflict")
        if not rows:
            following = None
            break
        for row in rows:
            check(active())
            if len(hits) == CENTER_PAGE or scanned == CENTER_SCAN:
                following = (scope, offset, previous)
                break
            previous = row["id"]
            offset += 1
            scanned += 1
            pid = row["projectID"]
            if pid not in names or row["archived"] != archived or status and category(row) != status:
                continue
            row["title"] = visible(row["title"])
            try:
                if not query or _match(store, row, query, names[pid], active):
                    hits.append(row)
            except (ValueError, Reject, OSError):
                check(active())
                skipped = True
        else:
            if len(rows) == 16:
                continue
            following = None
        break
    # Authorizations and head/metadata revisions may have changed during the scan.
    with store.tx() as db:
        for item in hits:
            check(active())
            check_head(store, db, item)
    return dict(hits=hits, following=following, skipped=skipped)


def center_current(root, item):
    store = Store(root)
    with store.tx() as db:
        check_head(store, db, item)
    return True


def attachment(root, project, task, meta, *, raw=False):
    store = Store(root)
    with store.tx() as db:
        t = get_task(store, db, task)
        check(t["grant"] == project and meta in t.get("attachments", []))
        grant = binding(store, db, project)
        excluded(db, grant, meta["path"])
        if raw:
            value, stamp = read_file(grant, text(meta["path"], 1024), 32768, versioned=True)
            current = dict(path=meta["path"], size=len(value), sha256=digest(value), version=stamp)
        else:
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


PAGE = 8


def _backward(store, db, project, task, active):
    """Bounded local display path. Never used to construct a model request."""
    selected = get_task(store, db, task)
    first = selected.get("thread", task)
    seen = set()
    current, newer = task, None
    while current:
        check(current not in seen and len(seen) < transcript.MAX_TURNS and active())
        row = selected if not newer else load(db, uid(current), LOCAL, selected["grant"], local=True)
        check(
            row["id"] == current
            and row.get("peer") == row.get("grantPeer") == LOCAL
            and row.get("localOnly") is True and row.get("workbench") is True
            and row["project"] == selected["project"] and row["grant"] == selected["grant"]
            and modes.project_id(row) == project
            and modes.is_ordinary(row) == (project is None)
            and modes.mode(row) == modes.mode(selected)
            and row.get("goalLocal") == selected.get("goalLocal")
            and row.get("thread", current) == first
            and (not newer or (row.get("nextTask") == newer and goal.past_turn(row)))
            and (not row.get("previousTask")) == (current == first),
            "notShared",
        )
        seen.add(current)
        newer, current = current, row.get("previousTask")
        check(not current or current not in seen)
        yield row


def _answer(row):
    return (row["plan"] + "\n" if row.get("plan") else "") + row["output"]


def history_stamp(store):
    # Refresh already checks current grant/root and selected task. Skip a second
    # walk only when SQLite files are unchanged (including WAL if enabled).
    files = []
    for path in (store.path, store.path.with_name(store.path.name + "-wal")):
        try:
            st = path.lstat()
        except FileNotFoundError:
            if path == store.path:
                raise
            continue
        files.append((st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns, st.st_size))
    return tuple(files)


def earlier(root, project, task, run, thread_id, recent_ids, page, active):
    """Page 0 is the usual eight preview turns. Page 1 starts with the ninth predecessor."""
    check(type(page) is int and 0 < page * PAGE < transcript.MAX_TURNS and len(recent_ids) == PAGE)
    store = Store(root)
    rows = []
    with store.tx() as db:
        for n, row in enumerate(_backward(store, db, project, task, active)):
            if n == 0:
                check(row["run"] == run and row.get("thread", task) == thread_id)
            elif n <= PAGE:
                check(row["id"] == recent_ids[-n])
            elif n > page * PAGE:
                answer = _answer(row)
                rows.append(dict(
                    id=row["id"], prompt=row["prompt"][:2048], answer=answer[:4096],
                    partial=len(row["prompt"]) > 2048 or len(answer) > 4096,
                ))
                if project and row.get("attachments") and "webOrigin" not in row:
                    rows[-1]["originals"] = (row["run"], row["attachments"])
                if len(rows) == PAGE:
                    break
        check(rows and active())
        get_task(store, db, task)
        stamp = history_stamp(store)
    return rows[::-1], rows[-1]["id"] != thread_id, stamp


def message(root, project, task, source, field):
    """Read exactly one visible message, including the full version of a clipped prior turn."""
    check(field in ("prompt", "answer"))
    store = Store(root)
    with store.tx() as db:
        for row in _backward(store, db, project, task, lambda: True):
            if row["id"] == source:
                if field == "prompt":
                    return row["prompt"]
                return _answer(row) if source != task else row["output"]
        check(False, "notShared")
