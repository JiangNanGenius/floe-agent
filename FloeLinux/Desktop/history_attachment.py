# SPDX-License-Identifier: MPL-2.0
"""Native attachment chips. No attachment bodies in history, model inputs or new RPCs."""

import os
import stat
from io import BytesIO
from pathlib import PurePosixPath
from threading import Event

import local_reading as local
from reading_panel import allowed, watch
import task_inspector as panel
from files import DENY, parent
from store import Store, check, member, text, uid
from tasks import load
from workbench import LOCAL


def recent(root, detail, previous):
    """Join only the eight displayed predecessors, off the GTK thread."""
    turns = detail.get("history")
    project = detail["projectID"]
    if not project or not turns or detail.get("archived"):
        return
    if previous and all(detail.get(k) == previous.get(k) for k in ("projectID", "id", "thread", "run")):
        old = previous.get("history", ())
        if [t["id"] for t in turns] == [t["id"] for t in old] and all("originals" in t for t in old):
            for t, prior in zip(turns, old):
                t["originals"] = prior["originals"]
            return
    try:
        store = Store(root)
        with store.tx(timeout=0.05) as db:
            chain = local._backward(store, db, project, detail["id"], lambda: True)
            head = next(chain)
            check(
                head["run"] == detail["run"]
                and head.get("thread", head["id"]) == detail["thread"]
                and "webOrigin" not in head
            )
            found = []
            for turn in reversed(turns):
                row = next(chain)
                check(row["id"] == turn["id"] and "webOrigin" not in row)
                found.append((row["run"], row.get("attachments", [])))
            for turn, refs in zip(reversed(turns), found):
                turn["originals"] = refs
    except (*panel.ERRORS, StopIteration):
        # An unavailable project should not take down the service refresh.
        return


def name(meta):
    if not isinstance(meta, dict):
        return None
    try:
        path = text(meta["path"], 1024)
        check(
            local.visible(path)
            and all(
                part and part.isprintable() and not DENY.search(part) and "\\" not in part
                for part in path.split("/")
            )
        )
        return PurePosixPath(path).name
    except panel.ERRORS:
        return None


def complete(meta):
    if not name(meta) or set(meta) != {"path", "size", "version", "sha256"}:
        return False
    version = meta["version"]
    try:
        member(meta["sha256"])
    except panel.ERRORS:
        return False
    return (
        type(meta["size"]) is int
        and 0 < meta["size"] <= 32768
        and type(version) is list
        and len(version) == 4
        and all(type(x) is int for x in version)
    )


def verify(root, key, source, run, index, meta, active, *, chain):
    """Full lineage before opening. Recheck the selected and source rows before display."""
    check(active() and key[0] and complete(meta))
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        head = panel.current(store, db, key)
        check("webOrigin" not in head)
        if chain:
            row = next((t for t in local._backward(store, db, *key[:2], active) if t["id"] == source), None)
        else:
            row = load(db, uid(source), LOCAL, key[0], local=True)
        check(
            row
            and row["id"] == source
            and row["run"] == run
            and row.get("thread", source) == key[3]
            and row["project"] == head["project"]
            and row["grant"] == key[0]
            and row.get("peer") == row.get("grantPeer") == LOCAL
            and row.get("workbench") is True
            and row.get("localOnly") is True
            and "webOrigin" not in row
            and db.execute(
                "SELECT 1 FROM tasks WHERE id=? AND peer=? AND grantID=? AND project=? AND run=?",
                (uid(source), LOCAL, key[0], row["project"], uid(run)),
            ).fetchone(),
            "notShared",
        )
        items = row.get("attachments")
        check(type(items) is list and 0 <= index < len(items) <= 4 and items[index] == meta)
        grant = local.binding(store, db, key[0])
        local.excluded(db, grant, meta["path"])
        with parent(grant, meta["path"]) as (fd, leaf):
            st = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
            check(
                stat.S_ISREG(st.st_mode)
                and st.st_nlink == 1
                and st.st_uid == os.geteuid()
                and st.st_dev == grant["dev"]
                and st.st_size == meta["size"]
                and [st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns] == meta["version"]
                and active(),
                "conflict",
            )
    return True


def read(root, key, source, run, index, meta, active):
    verify(root, key, source, run, index, meta, active, chain=True)
    raw = local.attachment(root, key[0], source, meta, raw=True)
    check(active())
    if raw.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff")):
        import creative_store

        _, image = creative_store.image(raw)
        image.thumbnail((1024, 1024))
        with BytesIO() as stream:
            image.save(stream, format="PNG")
            return "image", stream.getvalue()
    value = raw.decode("utf-8")
    check(local.visible(value) and all(ord(c) >= 32 or c in "\n\r\t" for c in value))
    return "text", value


def add(w, ui, box, source, run, items):
    if not items or not isinstance(items, list) or len(items) > 4:
        return
    key = panel.owner(w)
    if not key or not key[0] or not allowed(w, key[0]):
        return
    for index, meta in enumerate(items):
        leaf = name(meta)
        if not leaf or not complete(meta) or not run:
            box.append(ui.label(ui.tr("No verified original", "无法核验附件原件"), "small"))
            continue

        def chip(index, meta, leaf):
            button = ui.button(
                leaf, lambda: preview(w, ui, button, key, source, run, index, meta), "mail-attachment"
            )
            hint = ui.tr("Preview attachment", "预览附件") + " · " + meta["path"]
            button.set_tooltip_text(hint)
            button.update_property([ui.gtk.AccessibleProperty.LABEL], [hint])
            button.set_halign(ui.gtk.Align.END)
            button.get_child().get_last_child().set_max_width_chars(28)
            box.append(button)

        chip(index, meta, leaf)


def preview(w, ui, button, key, source, run, index, meta):
    closed = Event()

    def current():
        return (
            not closed.is_set()
            and key == panel.owner(w)
            and allowed(w, key[0])
            and button.get_root() == w.win
            and button.get_mapped()
        )

    if not current() or not w.inspector.allowed():
        return
    title = ui.tr("Attachment preview", "附件预览")
    dialog, col = w.modal(title, width=560, height=430)
    col.append(ui.label(name(meta), "section", True))
    body = ui.box(True, 4)
    col.append(body)
    body.append(ui.label(ui.tr("Loading…", "正在读取…"), "small"))

    def clear(*_):
        closed.set()
        ui.clear(body)

    dialog.connect("unrealize", clear)

    def close():
        if not closed.is_set():
            clear()
            dialog.close()

    def active():
        return not closed.is_set()

    args = w.root, key, source, run, index, meta, active

    def valid():
        try:
            return verify(*args, chain=False)
        except panel.ERRORS:
            return False

    def audit():
        if not current() or not valid():
            close()
            return False
        return True

    def finish(value):
        if not current():
            close()
            return
        ui.clear(body)
        if not value or not valid():
            body.append(
                ui.label(ui.tr("File changed or unavailable.", "文件已变化或无法读取。"), "small", True)
            )
            return
        kind, data = value
        if kind == "text":
            body.append(ui.label(data, "answer", True, selectable=True))
        else:
            texture = ui.gdk.Texture.new_from_bytes(ui.glib.Bytes.new(data))
            body.append(ui.gtk.Picture(paintable=texture, can_shrink=True))
        ui.glib.timeout_add(350, audit)

    watch(w, ui, dialog, current)
    w.async_call(lambda: read(*args), finish)
