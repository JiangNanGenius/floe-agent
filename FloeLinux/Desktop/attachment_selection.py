# SPDX-License-Identifier: MPL-2.0
"""Owner-only, all-or-nothing additions to an existing project home draft."""

import os
from pathlib import PurePosixPath
import sqlite3
import stat

import desktop_ops
import document_preview
import library
import unsent_drafts
import workbench
from files import parent
from store import Reject, Store, check, uid

ERRORS = (OSError, Reject, sqlite3.Error, ValueError, KeyError, TypeError, AttributeError)


def allowed(w, pid):
    return bool(pid and w.project == pid and w.task is None and w.edit and w.edit.get("project") == pid
                and not w.temp and not w.closed and not w.goals.creating
                and any(p["id"] == pid and p["files"] for p in (w.state or {}).get("projects", [])))


def listing(root, pid, folder, reply):
    """Capture identity without reading the contents of unselected files."""
    stamps = {}
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = desktop_ops.binding(store, db, pid)
        excluded = library.excluded(db, grant, folder)
        prefix = folder + "/" if folder else ""
        with parent(grant, prefix + "entry") as (fd, _):
            directory = os.fstat(fd)
            for item in reply["entries"]:
                name = item["name"]
                if item["folder"] or name in excluded or "/" in name:
                    continue
                try:
                    st = os.stat(name, dir_fd=fd, follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISREG(st.st_mode) and st.st_nlink == 1:
                    stamps[prefix + name] = [st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns]
    reply["selection"] = (pid, folder, (directory.st_dev, directory.st_ino), stamps)
    return reply


def additions(existing, paths):
    seen = {item["path"] for item in existing}
    result = []
    for path in paths:
        if path not in seen:
            result.append(path)
            seen.add(path)
    check(len(existing) + len(result) <= 4, "tooLarge")
    return result


def directory(db, grant, index):
    pid, folder, identity, _ = index
    check(pid == grant["grantID"], "notShared")
    library.excluded(db, grant, folder)
    with parent(grant, (folder + "/" if folder else "") + "entry") as (fd, _):
        current = os.fstat(fd)
        check((current.st_dev, current.st_ino) == identity, "conflict")


def prepare(root, index, paths):
    pid, folder, _, stamps = index
    store = Store(root)
    result = []
    check(0 < len(paths) <= 4)
    with store.tx(timeout=0.1) as db:
        grant = desktop_ops.binding(store, db, pid)
        directory(db, grant, index)
        for path in paths:
            check(path in stamps and path.rpartition("/")[0] == folder)
            library.excluded(db, grant, path)
            check(PurePosixPath(path).suffix[1:].lower() not in document_preview.MAIN)
            meta, content = desktop_ops.read_attachment(grant, path)
            document_preview.preview(PurePosixPath(path).name, content.encode())
            check(meta["version"] == stamps[path], "conflict")
            result.append(meta)
    return result


def commit(root, pid, before, index, items):
    """Compare the persisted revision, then re-read every attachment under the owner lock."""
    check(before["project"] == pid == index[0] and items)
    paths = [m["path"] for m in items]
    check(additions(before["files"], paths) == paths)
    updated = dict(before, operationID=uid(), files=before["files"] + items)
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        saved = workbench.draft(store, pid, None, db=db)
        check(saved["revision"] == before["revision"] and saved["legacy"] == before["legacy"], "conflict")
        grant = desktop_ops.binding(store, db, pid)
        directory(db, grant, index)
        for item in items:
            check(index[3].get(item["path"]) == item["version"], "conflict")
        for item in updated["files"]:
            library.excluded(db, grant, item["path"])
        unsent_drafts.validate(grant, updated)
        return workbench.draft(store, pid, None, updated, db=db)


class Selection:
    def __init__(self, w, ui, index, status, current, done, toggle=None):
        self.w, self.ui, self.index, self.status = w, ui, index, status
        self.current, self.done, self.toggle = current, done, toggle
        self.generation = w.generation
        self.rows = {}
        self.anchor = self.token = None
        self.selecting = self.changing = False
        self.bar = ui.box(spacing=6)
        self.select = ui.button(ui.tr("Select", "选择"), lambda: self.set_mode(True), "object-select")
        self.cancel = ui.button(ui.tr("Cancel", "取消"), lambda: self.set_mode(False), "window-close", only=True)
        self.add = ui.box()
        self.bar.append(self.select)
        self.bar.append(self.cancel)
        self.bar.append(self.add)
        self.cancel.set_visible(False)

    def active(self):
        w = self.w
        return (self.current() and self.generation == w.generation and allowed(w, self.index[0])
                and not w.busy and not w.composing and self.bar.get_mapped())

    def row(self, path, name, preview):
        ui, gtk = self.ui, self.ui.gtk
        line = ui.box(spacing=4)
        mark = gtk.CheckButton(visible=False)
        mark.update_property([gtk.AccessibleProperty.LABEL], [name])
        line.append(mark)
        entry = ui.button(name, lambda: self.choose(path) if self.selecting else preview(), "text-x-generic")
        entry.set_hexpand(True)
        line.append(entry)
        self.rows[path] = line, mark

        def changed(*_):
            if not self.changing and self.selecting:
                self.anchor = path
                self.update()

        def pressed(gesture, count, x, y):
            mods = gesture.get_current_event_state()
            shift = bool(mods & ui.gdk.ModifierType.SHIFT_MASK)
            if shift or mods & ui.gdk.ModifierType.CONTROL_MASK:
                gesture.set_state(gtk.EventSequenceState.CLAIMED)
                if count == 1:
                    self.choose(path, shift)

        gesture = gtk.GestureClick(button=1)
        gesture.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        gesture.connect("pressed", pressed)
        line.add_controller(gesture)
        mark.connect("toggled", changed)
        return line

    def set_mode(self, selecting):
        if selecting and not self.active():
            return
        self.anchor = self.token = None
        self.selecting = selecting
        self.select.set_visible(not selecting)
        self.cancel.set_visible(selecting)
        self.ui.clear(self.add)
        for _, mark in self.rows.values():
            mark.set_visible(selecting)
            if not selecting:
                mark.set_active(False)
        if self.toggle:
            self.toggle(selecting)
        self.status.set_text(self.ui.tr("Select text files", "选择文本文件") if selecting else "")

    def choose(self, path, extend=False):
        if not self.active() or not self.rows[path][0].get_visible():
            return
        if not self.selecting:
            self.set_mode(True)
        visible = [k for k, (row, _) in self.rows.items() if row.get_visible()]
        if extend and self.anchor in visible:
            left, right = sorted((visible.index(self.anchor), visible.index(path)))
            self.changing = True
            for p in visible[left:right + 1]:
                self.rows[p][1].set_active(True)
            self.changing = False
            self.update()
        else:
            mark = self.rows[path][1]
            mark.set_active(not mark.get_active())

    def filtered(self):
        if self.selecting:
            self.anchor = None
            self.changing = True
            for row, mark in self.rows.values():
                if not row.get_visible():
                    mark.set_active(False)
            self.changing = False
            self.update()

    def paths(self):
        return [p for p, (row, mark) in self.rows.items() if row.get_visible() and mark.get_active()]

    def update(self):
        w, ui, tr = self.w, self.ui, self.ui.tr
        token = self.token = object()
        ui.clear(self.add)
        if not self.active():
            return
        paths = self.paths()
        if not paths:
            self.status.set_text(tr("Select text files", "选择文本文件"))
            return
        try:
            new = additions(w.files, paths)
        except Reject:
            self.status.set_text(tr("Up to 4 attachments in total", "附件合计最多 4 份"))
            return
        if not new:
            self.status.set_text(tr("Already attached", "已在附件中"))
            return
        original = w.files.copy()
        operation = w.edit["operationID"]
        failure = tr("Check access and file versions. Text only, 32 KiB each, 64 KiB total.",
                     "请核对权限和文件版本。仅限文本，每份 32 KiB，合计 64 KiB。")
        self.status.set_text(tr("Checking…", "正在核对…"))

        def live():
            return (self.token is token and self.selecting and self.active()
                    and paths == self.paths() and original == w.files and w.edit["operationID"] == operation)

        def checked(items):
            if not live():
                if self.token is token and self.active():
                    self.status.set_text(tr("Draft changed. Select again.", "草稿已变化，请重新选择。"))
                return
            if not items or sum(i["size"] for i in original + items) > 65536:
                self.status.set_text(failure)
                return

            def add():
                if not live():
                    if self.token is token and self.active():
                        self.status.set_text(tr("Draft changed. Select again.", "草稿已变化，请重新选择。"))
                    return
                if not button.get_sensitive():
                    return
                button.set_sensitive(False)
                try:
                    row = commit(w.root, self.index[0], w.draft_values(), self.index, items)
                except ERRORS:
                    self.status.set_text(tr("Not added. Check the draft, files and access.",
                                            "未添加，请核对草稿、文件和权限。"))
                    button.set_sensitive(True)
                    return
                self.token = None
                w.cancel_save()
                w.edit, w.persisted_operation = row, row["operationID"]
                w.files = row["files"].copy()
                self.done()
                w.buf.select_range(w.buf.get_iter_at_offset(row["cursor"]), w.buf.get_iter_at_offset(row["anchor"]))

            button = ui.button(tr("Add as Attachments", "添加为附件"), add, "mail-attachment", "primary")
            self.add.append(button)
            n = len(items)
            self.status.set_text(tr(f"{n} new · Sent to the model only when you send.",
                                    f"新增 {n} 份 · 发送时才会交给模型。"))

        w.async_call(lambda: prepare(w.root, self.index, new), checked)
