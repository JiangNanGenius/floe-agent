# SPDX-License-Identifier: MPL-2.0
"""Local owner operations. No socket methods, extra grants or model context."""

import os
import re
import sqlite3
import stat
import unicodedata
import weakref
from pathlib import PurePosixPath
from dataclasses import dataclass

import conversation_mode as modes
import document_preview as docs
import goal
import models
import reasoning
import transcript_text as transcript
from desktop_ops import _PRIVATE, binding, details, read_attachment
from files import parent, read_file
from library import decorate, excluded
from task_selection import category
from store import Reject, Store, check, digest, encode, text, uid
from tasks import load
from workbench import LOCAL, desktop_heads, draft, get_task


def identity(fd):
    st = os.fstat(fd)
    return st.st_dev, st.st_ino


def limit(path):
    return docs.MAX_OFFICE if PurePosixPath(path).suffix.lower() in (".docx", ".xlsx", ".pptx") else docs.MAX_TEXT


def source(db, grant, path, *, for_open=False, ceiling=None):
    excluded(db, grant, text(path, 1024))
    with parent(grant, path) as (fd, _):
        location = identity(fd)
        maximum = docs.MAX_OFFICE if for_open else limit(path)
        if ceiling is not None:
            maximum = min(maximum, ceiling)
        raw, version = read_file(grant, path, maximum, versioned=True)
        with parent(grant, path) as (again, _):
            check(location == identity(again))
    return raw, (location, version, digest(raw))


PICTURE_TYPES = {".png": "PNG", ".jpg": "JPEG", ".jpeg": "JPEG"}


def picture_type(path):
    return PICTURE_TYPES.get(PurePosixPath(path).suffix.lower())


def picture_identity(db, grant, path, *, allow_missing=False):
    excluded(db, grant, text(path, 1024))
    with parent(grant, path) as (fd, leaf):
        try:
            st = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            if not allow_missing:
                raise
            return identity(fd), None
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


def _copy_scope(store, grant, project, path):
    db = store.path.lstat()
    return ((store.identity, project, path), (db.st_dev, db.st_ino),
            (grant["project"], grant["root"], grant["dev"], grant["ino"]))


def read_document(root, project, path, active, *, expected=None):
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        if expected is not None:
            check(active() and expected.owner == (store.identity, project, path))
            verify_source(db, grant, path, {"stamp": expected.changed})
        scope = _copy_scope(store, grant, project, path)
        raw, stamp = source(db, grant, path)
        if expected is not None:
            check(stamp == expected.changed, "conflict")
    value = docs.preview(PurePosixPath(path).name, raw)
    check(active())
    with store.tx() as db:
        grant = binding(store, db, project)
        check(scope == _copy_scope(store, grant, project, path), "notShared")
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
    result = dict(content=value["text"], attachment=attachment, view=value, stamp=stamp, data=raw, movable=movable)
    if not value["truncated"] and any(f["editable"] for f in value["fields"]):
        result["copy_scope"] = scope
    if value["kind"] in docs.MAIN:
        result["office_owner"] = (store.identity, project, path)
    return result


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
    return append_change(saved, content + ("\n\n" if content else "") + quote)


def append_change(saved, result):
    cursor, anchor = saved["cursor"], saved["anchor"]
    end = len(saved["content"])
    check(0 <= cursor <= end and 0 <= anchor <= end)
    check(len(result.encode()) <= 16384, "tooLarge")
    # Follow the end only when already there. Do not move a working caret or selection.
    if cursor == anchor and (cursor == end or not saved.get("task")):
        cursor = anchor = len(result)
    return dict(saved, content=result, cursor=cursor, anchor=anchor, operationID=uid())


def check_pending_edit(store, db, owner, item):
    project, task, run, thread = owner
    origin = get_task(store, db, task)
    modes.require_project(origin, project)
    check(reasoning.local(origin) and origin["id"] == task and origin["run"] == run
          and origin.get("thread", task) == thread and not origin.get("stop")
          and not origin.get("nextTask") and not origin.get("answerJob"), "conflict")
    info = details(store, db, origin)
    check(not info["archived"] and (info.get("pendingActions") or info["follow"]), "conflict")
    check(not any(row["id"] == item for key in ("backlog", "queue") for row in origin.get(key, [])), "conflict")


def restore_pending_edit(store, owner, item, saved, value):
    """Only the failed edit returns. Never recreate or change a queue row."""
    project, task, run, _ = owner
    text(value, 16384)
    prefix = saved["content"]
    change = append_change(dict(saved, task=task), prefix + ("\n\n" if prefix else "") + value)
    with store.tx(timeout=0.05) as db:
        check_pending_edit(store, db, owner, item)
        if project:
            check((saved["project"], saved["task"], saved["run"]) == (project, task, run), "conflict")
        return draft(store, project, task, change, db=db)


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
    return _commit_insert(root, project, task, run, path, snapshot, saved, change)


def append_preview(root, project, task, path, snapshot, span, saved):
    """Commit only to this conversation. The unscoped home draft is shared."""
    check(project and task and not snapshot["view"]["truncated"])
    value = snapshot["content"]
    start, end = span
    check(0 <= start < end <= len(value) and value[start:end].strip())
    result = appended(saved["content"], value[start:end])
    change = append_change(saved, result)
    return _commit_insert(root, project, task, saved.get("run"), path, snapshot, saved, change)


def _commit_insert(root, project, task, run, path, snapshot, saved, change):
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        grant = binding(store, db, project)
        persisted = draft(store, project, task, db=db)
        check(all(saved[k] == persisted[k] for k in ("revision", "content", "cursor", "anchor", "files")), "conflict")
        if saved["revision"] is not None:
            check(saved["operationID"] == persisted["operationID"] and saved["taskMode"] == persisted["taskMode"],
                  "conflict")
        if task:
            check(saved.get("project") == project and saved.get("task") == task and saved.get("run") == run,
                  "conflict")
            origin = get_task(store, db, task)
            check(origin["grant"] == project and origin["run"] == run and "webOrigin" not in origin)
            info = details(store, db, origin)
            check(not info["archived"] and not info.get("goal") and not info.get("modelChanged")
                  and not info.get("nextTask") and not info.get("recoveringAnswer")
                  and (info["follow"] or info["canStop"]))
        else:
            check(saved["project"] == project == persisted["project"] and saved["legacy"] == persisted["legacy"])
        verify_source(db, grant, path, snapshot)
        return draft(store, project, task, change, db=db)


@dataclass(frozen=True)
class SavedCopy:
    project: str
    path: str
    stamp: tuple


@dataclass(frozen=True)
class OfficeCopy(SavedCopy):
    """Only an Office copy is eligible for the existing application chooser."""


def publish(db, grant, target, directory, data, active, *, receipt_project=None, before_link=None):
    excluded(db, grant, text(target, 1024))
    with parent(grant, target) as (fd, leaf):
        check(identity(fd) == directory and os.fstat(fd).st_uid == os.geteuid())
        check(active())
        created = docs.save_copy(fd, leaf, data, before_link=before_link)
        if receipt_project is not None:
            raw, stamp = source(db, grant, target, ceiling=len(data))
            check(raw == data and stamp[0] == directory and tuple(stamp[1][:2]) == created, "conflict")
            kind = OfficeCopy if PurePosixPath(target).suffix[1:].lower() in docs.MAIN else SavedCopy
            return kind(receipt_project, target, stamp)
        check(read_file(grant, target, len(data)) == data)
    return target


def duplicate_document(root, project, path, snapshot, suffix, active, *, for_open=False):
    """Publish an exact copy of the previewed bytes next to the original."""
    check(suffix in ("副本", "copy") and active())
    src = PurePosixPath(path)
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        data, stamp = source(db, grant, path, for_open=for_open)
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


@dataclass(frozen=True)
class OfficeConflict:
    # Transient editor decision. Never persist the edits or treat this as a grant.
    owner: tuple
    before: tuple
    changed: tuple
    leaf: str
    edits: str


def copy_activation(root, project, path, owner, directory):
    """Worker only. Check the editor's grant and original folder, never the changed leaf."""
    store = Store(root)
    check(owner == (store.identity, project, path), "notShared")
    with store.tx(timeout=0) as db:
        db.execute("PRAGMA query_only=ON")
        # Don't keep a write reservation across a potentially slow mount.
        db.rollback()
        grant = binding(store, db, project)
        excluded(db, grant, path)
        with parent(grant, path) as (folder, _):
            check(identity(folder) == directory, "conflict")
        return grant["project"], grant["root"], grant["dev"], grant["ino"]


COPY_MISSING = object()


def copy_recheck(root, project, path, scope, stamp, task):
    """Refresh worker. A changed leaf can enter the original conflict flow; a new folder cannot."""
    import task_inspector

    store = Store(root)
    with store.tx(timeout=0.025) as db:
        db.execute("PRAGMA query_only=ON")
        db.rollback()
        grant = binding(store, db, project)
        check(_copy_scope(store, grant, project, path) == scope, "notShared")
        if task:
            task_inspector.current(store, db, task)
        folder, version = picture_identity(db, grant, path, allow_missing=True)
        check(folder == stamp[0], "notShared")
        return COPY_MISSING if version is None else list(version) != stamp[1]


def copy_activation_current(root, project, path, owner, proof, *, scope=None, task=None):
    """Delivery fence only. No project filesystem operation on the GTK thread."""
    try:
        store = Store(root)
        check(owner == (store.identity, project, path))
        with store.tx(timeout=0) as db:
            db.execute("PRAGMA query_only=ON")
            row = db.execute("SELECT project,root,dev,ino FROM grants "
                             "WHERE peer=? AND grantID=? AND files=1", (LOCAL, project)).fetchone()
            check(row and tuple(row) == proof and models.current(db)["executor"])
            if scope is not None:
                check(_copy_scope(store, row, project, path) == scope)
                if task:
                    pid, cid, run, thread, _ = task
                    check(pid == project and db.execute(
                        "SELECT 1 FROM tasks WHERE id=? AND peer=? AND grantID=? AND run=? "
                        "AND NOT EXISTS (SELECT 1 FROM desktop_threads WHERE grantID=? AND thread=? AND archived=1)",
                        (cid, LOCAL, pid, run, pid, thread)).fetchone())
            excluded(db, row, path)
        return True
    except (OSError, ValueError, Reject, sqlite3.Error):
        return False


def reload_current(root, project, path, conflict, document):
    """Only metadata on the UI thread, as with check_picture."""
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            check(document["stamp"] == conflict.changed and
                  document.get("office_owner") == conflict.owner == (store.identity, project, path))
            verify_source(db, binding(store, db, project), path, document)
        return True
    except (OSError, ValueError, Reject, sqlite3.Error):
        return False


def copy_document(root, project, path, snapshot, leaf, changes, active, *,
                  receipt=False, review=False, confirmed=None, task=None):
    src = PurePosixPath(path)
    check(leaf == PurePosixPath(leaf).name and src.suffix.lower() == PurePosixPath(leaf).suffix.lower())
    check(not snapshot["view"]["truncated"] and changes and active())
    target = str(src.with_name(leaf))
    check(path != target)
    result = docs.render_copy(src.name, snapshot["data"], changes)
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        scope = snapshot.get("copy_scope")
        if scope is not None:
            check(scope == _copy_scope(store, grant, project, path), "notShared")
        if task is not None:
            import task_inspector
            # The same BEGIN IMMEDIATE covers this read and publication.
            check(scope is not None and task[0] == project, "notShared")
            task_inspector.current(store, db, task)
        previous = snapshot["stamp"]
        with parent(grant, path) as (fd, _):
            check(identity(fd) == previous[0], "conflict")
        current = source(db, grant, path)[1]
        office = receipt and src.suffix[1:].lower() in docs.MAIN
        owner = store.identity, project, path
        if office and review:
            check(snapshot.get("office_owner") == owner and digest(snapshot["data"]) == previous[2])
            check(snapshot["view"]["kind"] == src.suffix[1:].lower() and active())
        if current != previous or confirmed is not None:
            check(office and review and current != previous and current[0] == previous[0], "conflict")
            excluded(db, grant, text(target, 1024))
            verify_source(db, grant, path, {"stamp": current})
            decision = OfficeConflict(owner, previous, current, leaf, digest(encode(changes)))
            if confirmed is None:
                return decision
            check(decision == confirmed, "conflict")

        def admit():
            check(active(), "cancelled")

        def recheck():
            admit()
            live = binding(store, db, project)
            verify_source(db, live, path, {"stamp": current})
            if scope is not None:
                check(scope == _copy_scope(store, live, project, path), "notShared")
            return admit

        return publish(db, grant, target, previous[0], result, active,
                       receipt_project=project if receipt else None, before_link=recheck)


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
    if center and center.get("searchQuery") == query:
        hits = _message_hits(turns, _terms(query), active)
    else:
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


def _read_head(store, item, active):
    with store.tx() as db:
        turns, versions = thread(db, store, item["projectID"], item["id"], active, center=item)
        if not turns[0]["prompt"]:
            # A pin or archive revision does not mean the generated title was renamed.
            name = db.execute("SELECT name FROM desktop_threads WHERE grantID=? AND thread=?",
                              (item["projectID"] or modes.ORDINARY, item["thread"])).fetchone()
            item["title"] = visible(name[0]) if name and name[0] else ""
    return turns, versions


def search_scope(projects, names, query=""):
    """Labels affect paging only when a project starts or stops matching."""
    grants = frozenset((p["id"], p.get("folder"), p.get("files")) for p in projects if p["id"] in names)
    matching = frozenset()
    if query:
        try:
            matching = frozenset(pid for pid, name in names.items()
                                 if transcript.find([dict(id="", prompt="", answer=name, status="")], query))
        except ValueError:
            # Leave invalid input handling to the actual search. Never reuse
            # a cursor across ambiguous changes to these labels.
            matching = frozenset(names.items())
    return grants, None in names, matching


def _match(store, item, query, project_name, active):
    turns, versions = _read_head(store, item, active)
    # Use exactly the same character offsets and message order as the inline reader.
    hits = transcript.find(turns, query)
    if hits:
        index, field, start, end = hits[0]
        item.update(match=turns[index]["id"], matchVersion=versions[index],
                    excerpt=_snippet(turns[index][field], start, end))
        return True
    return bool(transcript.find([dict(id="", prompt=item["title"], answer=project_name, status="")], query))


def _terms(query):
    parts = re.findall(r'["“”]([^"“”]*)(?:["“”]|$)|([^"“”\s]+)', query)
    return list(dict.fromkeys((phrase or word).strip()[:128 if phrase else 64].casefold()
                              for phrase, word in parts if (phrase or word).strip()))[:8]


def _fold(text):
    if text.isascii():
        return text.lower()
    return "".join(c for c in unicodedata.normalize("NFKD", text.casefold()) if not unicodedata.combining(c))


def _message_hits(turns, terms, active):
    """All terms must occur within one visible message. Map to original GTK character offsets."""
    needles = [_fold(t) for t in terms]
    if not needles or not all(needles):
        return []
    hits = []
    for index, turn in enumerate(turns):
        for field in ("prompt", "answer"):
            check(active())
            source = turn[field]
            folded = _fold(source)
            if not all(term in folded for term in needles):
                continue
            ranges = []
            for term in needles:
                pos = 0
                while (start := folded.find(term, pos)) != -1:
                    if len(ranges) + len(hits) >= transcript.MAX_HITS:
                        raise ValueError()
                    pos = start + len(term)
                    ranges.append((start, pos))
            # Map only needed boundaries, not a Python list the size of the entire message.
            spans = []
            for start, end in sorted(ranges):
                if spans and spans[-1][1] >= start:
                    spans[-1] = (spans[-1][0], max(end, spans[-1][1]))
                else:
                    spans.append((start, end))
            if not source.isascii():
                starts, ends = {}, {}
                offset = i = 0
                for j, char in enumerate(source):
                    if j % 4096 == 0:
                        check(active())
                    width = len(_fold(char))
                    if not width:
                        if i and spans[i - 1][1] == offset:
                            ends[spans[i - 1][1]] = j + 1
                        continue
                    while i < len(spans) and spans[i][0] < offset + width:
                        left, right = spans[i]
                        starts.setdefault(left, j)
                        if right > offset + width:
                            break
                        ends[right] = j + 1
                        i += 1
                    offset += width
                spans = [(starts[a], ends[b]) for a, b in spans]
            hits.extend((index, field, a, b) for a, b in spans)
    return hits


def _message_rows(store, row, query, terms, active):
    turns, versions = _read_head(store, row, active)
    found = {}
    for i, field, a, b in _message_hits(turns, terms, active):
        found.setdefault((i, field), (a, b))
    if not found and _message_hits([dict(prompt=row["title"], answer="")], terms, active):
        yield row
    for (i, field), span in reversed(found.items()):
        yield dict(row, match=turns[i]["id"], matchVersion=versions[i], searchField=field,
                   searchQuery=query, excerpt=_snippet(turns[i][field], *span))


def task_search(root, names, query, cursor, active):
    """Global search excludes archives and never treats project names as messages."""
    check(len(query) <= transcript.MAX_QUERY and active())
    terms = _terms(query)
    if not terms:
        return dict(hits=[], following=None, skipped=False)
    return center_page(root, names, False, "", query, cursor, active, terms=terms)


def center_page(root, names, archived, status, query, cursor, active, *, terms=None):
    """Return only heads and short excerpts. Release SQLite between conversations."""
    check(len(query) <= transcript.MAX_QUERY and active())
    store = Store(root)
    grants = {modes.ORDINARY if pid is None else pid for pid in names}
    scope = (tuple(sorted(grants)), archived, status, query)
    resume = None
    if terms:
        scope += ("messages",)
        if cursor:
            prior, cursor, resume = cursor
            check(prior == scope, "conflict")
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
            check(not resume, "conflict")
            following = None
            break
        for row in rows:
            check(active())
            if len(hits) == CENTER_PAGE or scanned == CENTER_SCAN:
                following = (scope, offset, previous)
                break
            before = (scope, offset, previous) if offset else None
            key = (row["id"], row["version"], row["metadata"])
            check(not resume or resume[0] == key, "conflict")
            previous = row["id"]
            offset += 1
            scanned += 1
            pid = row["projectID"]
            if pid not in names or row["archived"] != archived or status and category(row) != status:
                continue
            row["title"] = visible(row["title"])
            try:
                if terms:
                    skip = resume[1] if resume else 0
                    resume = None
                    for i, item in enumerate(_message_rows(store, row, query, terms, active)):
                        if i < skip:
                            continue
                        if len(hits) == CENTER_PAGE:
                            following = before
                            resume = (key, i)
                            break
                        hits.append(item)
                    if resume:
                        break
                elif not query or _match(store, row, query, names[pid], active):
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
    if terms and (following or resume):
        following = (scope, following, resume)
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
