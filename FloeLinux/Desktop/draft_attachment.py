# SPDX-License-Identifier: MPL-2.0
"""Local, version-bound preview and removal of project draft attachments."""

import os
import stat
from threading import Event

import attachment_selection as selection
import desktop_ops
import history_attachment as history
import library
import local_reading
import workbench
from files import parent
from store import Store, check, uid


def original(root, project, revision, index, meta, action, active, *, task=None, run=None):
    """Only the persisted reference can name a file. Directory rows never read siblings."""
    check(active() and project and revision and history.complete(meta))
    store = Store(root)
    path = meta["path"]
    folder, _, leaf = path.rpartition("/")
    with store.tx(timeout=0.025) as db:
        saved = workbench.draft(store, project, task, db=db)
        if task:
            origin = workbench.get_task(store, db, task)
            check(saved["run"] == run == origin["run"] and workbench.accepts_files(db, origin), "notShared")
        check(saved["revision"] == revision and 0 <= index < len(saved["files"]) <= 4
              and saved["files"][index] == meta and active(), "conflict")
        grant = desktop_ops.binding(store, db, project)
        check(grant["files"], "notShared")
        library.excluded(db, grant, path)
        with parent(grant, path) as (fd, name):
            def verify():
                st = os.stat(name, dir_fd=fd, follow_symlinks=False)
                check(active() and stat.S_ISREG(st.st_mode) and st.st_nlink == 1
                      and st.st_uid == os.geteuid() and st.st_dev == grant["dev"]
                      and st.st_size == meta["size"]
                      and [st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns] == meta["version"], "conflict")

            verify()
            if action == "check":
                return True
            current, body = desktop_ops.read_attachment(grant, path)
            check(current == meta and local_reading.visible(body))
            if action == "read":
                result = body
            else:
                check(action == "folder")
                rows = desktop_ops.browse(grant, folder, exclude=library.excluded(db, grant, folder))
                result = ([row for row in rows["entries"] if row["name"] != leaf
                           and local_reading.visible(row["name"])], rows["limited"])
            with parent(grant, path) as (again, _):
                check(local_reading.identity(fd) == local_reading.identity(again))
            verify()
            return result


def remove(root, project, before, index, meta):
    # A stale or deleted file must still be detachable. Do not open it to remove its reference.
    check(project and before["project"] == project and before["revision"])
    files = before["files"].copy()
    check(0 <= index < len(files) <= 4 and files.pop(index) == meta)
    return _update(root, project, before, files)


def remove_all(root, project, before, displayed):
    check(project and before["project"] == project and before["revision"])
    check(0 < len(displayed) <= 4 and before["files"] == displayed, "conflict")
    return _update(root, project, before, [], bulk=True)


def _update(root, project, before, files, *, bulk=False, preview=None):
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        if bulk or preview:
            grant = desktop_ops.binding(store, db, project)
            check(grant["files"], "notShared")
        saved = workbench.draft(store, project, before.get("task"), db=db)
        check(saved["revision"] == before["revision"] and saved["files"] == before["files"], "conflict")
        if preview:
            path, stamp = preview
            check(saved.get("legacy") == before.get("legacy"), "conflict")
            check(local_reading.source(db, grant, path)[1] == stamp, "conflict")
        updated = dict(before, files=files, operationID=uid())
        return workbench.draft(store, project, before.get("task"), updated, db=db)


def detach_one(w, project, index, meta, status, tr):
    return _detach(w, status, tr, lambda: remove(w.root, project, w.draft_values(), index, meta))


def _detach(w, status, tr, update):
    try:
        updated = update()
    except selection.ERRORS:
        status.set_text(tr("Draft changed or unavailable.", "草稿已变化或不可用。"))
        return False
    w.cancel_save()
    w.edit, w.persisted_operation = updated, updated["operationID"]
    w.files = updated["files"].copy()
    w.render()
    w.buf.select_range(w.buf.get_iter_at_offset(updated["cursor"]), w.buf.get_iter_at_offset(updated["anchor"]))
    return True


def change_preview(root, project, before, path, snapshot, *, remove):
    """Change only the exact version displayed. Never infer a different action on retry."""
    meta = snapshot["attachment"]
    folder, version, digest = snapshot["stamp"]
    check(project == before["project"] and project and history.complete(meta))
    check(meta["path"] == path and meta["version"] == version and meta["sha256"] == digest, "conflict")
    if not remove:
        index = project, path.rpartition("/")[0], folder, {path: version}
        return selection.commit(root, project, before, index, [meta])

    # Removing from a file preview requires the same identity as the draft chip.
    # The original chip remains available to detach a missing or replaced file.
    files = before["files"].copy()
    check(meta in files and before["revision"], "conflict")
    files.remove(meta)
    return _update(root, project, before, files, preview=(path, snapshot["stamp"]))


def file_action(browser, bar, status, project, path, snapshot, current):
    w, ui = browser.window, browser.ui
    tr = ui.tr
    meta = snapshot["attachment"]
    if not selection.allowed(w, project) or browser.owner != (project, w.task) or not history.complete(meta):
        return
    displayed = w.files.copy()
    removing = meta in displayed
    if not removing:
        notice = selection.duplicate_notice(displayed, [meta], tr)
        if notice:
            status.set_text(notice)
            return
        if len(displayed) >= 4 or sum(m["size"] for m in displayed) + meta["size"] > 65536:
            status.set_text(tr("Up to 4 attachments, 64 KiB total.", "附件最多 4 份，合计 64 KiB。"))
            return
        status.set_text(tr("Attachments go to the model when you send.", "发送时，附件会交给模型。"))

    def apply():
        if (not current() or not button.get_mapped() or not button.get_sensitive()
                or browser.owner != (project, w.task) or not selection.allowed(w, project)
                or not w.inspector.allowed() or browser.preedit):
            return
        if w.files != displayed:
            status.set_text(tr("Attachments changed. Reload the file.", "附件已变化，请重新加载文件。"))
            return
        try:
            updated = change_preview(w.root, project, w.draft_values(), path, snapshot, remove=removing)
        except selection.ERRORS:
            status.set_text(tr("Check the draft, file version and access.", "请核对草稿、文件版本和权限。"))
            return
        button.set_sensitive(False)
        w.cancel_save()
        w.edit, w.persisted_operation = updated, updated["operationID"]
        w.files = updated["files"].copy()
        browser.return_to_draft()

    caption = tr("Remove Attachment", "从附件移除") if removing else tr("Attach to draft", "附到草稿")
    button = ui.button(caption, apply, "list-remove" if removing else "mail-attachment", only=True)
    bar.append(button)


def menu(browser):
    """Expose the same verified references when a narrow inspector covers the composer."""
    bar = browser.attached
    if bar is None:
        return
    ui, w = browser.ui, browser.window
    ui.clear(bar)
    project = browser.project
    if not selection.allowed(w, project) or not w.files or browser.owner != (project, w.task):
        return
    generation = w.generation
    choice = ui.gtk.MenuButton()
    caption = ui.tr("Attachments", "附件")
    heading = ui.box(spacing=5)
    heading.append(ui.gtk.Image.new_from_icon_name("mail-attachment-symbolic"))
    heading.append(ui.label(str(len(w.files))))
    choice.set_child(heading)
    choice.set_tooltip_text(caption)
    choice.update_property([ui.gtk.AccessibleProperty.LABEL], [caption])
    entries = ui.box(True, 3)
    popup = ui.gtk.Popover(child=entries)
    choice.set_popover(popup)

    def pick(index, meta):
        def current():
            return (w.generation == generation and selection.allowed(w, project)
                    and w.page == "task" and w.inspector_open and browser.attached is bar
                    and index < len(w.files) and w.files[index] == meta)

        if (current() and choice.get_mapped() and popup.get_visible()
                and w.inspector.allowed() and w.flush(timeout=0.025)):
            popup.popdown()
            preview(w, ui, project, w.edit["revision"], index, meta, current)

    for index, meta in enumerate(w.files):
        if history.complete(meta):
            entry = ui.button(meta["path"], lambda i=index, m=meta: pick(i, m), "text-x-generic")
            entry.get_child().get_last_child().set_max_width_chars(35)
            entries.append(entry)
    if entries.get_first_child():
        displayed = w.files.copy()
        revision = None

        def capture(*_):
            nonlocal revision
            revision = w.edit and w.edit["revision"]

        def clear_all():
            if (w.closed or w.busy or w.composing or w.page != "task" or not w.inspector_open
                    or w.generation != generation or browser.attached is not bar or browser.project != project
                    or browser.owner != (project, w.task) or not choice.get_mapped() or not popup.get_visible()
                    or not selection.allowed(w, project) or not w.inspector.allowed()):
                return
            popup.popdown()
            if revision != w.edit["revision"] or not revision:
                w.banner.set_text(ui.tr("Draft changed or unavailable.", "草稿已变化或不可用。"))
                return
            _detach(w, w.banner, ui.tr, lambda: remove_all(w.root, project, w.draft_values(), displayed))

        popup.connect("show", capture)
        entries.append(ui.gtk.Separator())
        entries.append(ui.button(ui.tr("Remove All", "全部移除"), clear_all, "list-remove"))
        bar.append(choice)


def chip(w, ui, index, meta):
    project, generation = w.project, w.generation
    row = ui.box(spacing=3)
    tr = ui.tr
    key = meta["path"] if history.name(meta) else tr("Attachment", "附件")

    def current():
        return (generation == w.generation and w.page == "task" and selection.allowed(w, project)
                and index < len(w.files) and w.files[index] == meta)

    def start():
        return (current() and row.get_parent() == w.chips and row.get_mapped()
                and w.inspector.allowed() and w.flush(timeout=0.025))

    def detach():
        if start():
            detach_one(w, project, index, meta, w.banner, tr)

    def show():
        if start():
            preview(w, ui, project, w.edit["revision"], index, meta, current)

    view = ui.button(key, show, "mail-attachment")
    view.set_sensitive(history.complete(meta))
    view.set_hexpand(True)
    hint = tr("Preview attachment", "预览附件") + " · " + key
    view.set_tooltip_text(hint)
    view.update_property([ui.gtk.AccessibleProperty.LABEL], [hint])
    row.append(view)
    row.append(ui.button(tr("Remove ", "移除 ") + key, detach, "window-close", only=True))
    row.set_sensitive(not w.busy)
    w.chips.append(row)


def preview(w, ui, project, revision, index, meta, current):
    tr = ui.tr
    task, run = w.task, w.edit.get("run")
    layout = ui.margins(ui.box(True, 10), 18)
    dialog, _ = w.modal(tr("Attachment preview", "附件预览"), panel=layout, width=570, height=480)
    closed = Event()
    path = meta["path"]
    fields = ui.box(spacing=5)
    layout.append(fields)
    fields.append(ui.label(path, "section", hexpand=True))
    stack = ui.gtk.Stack(vexpand=True)
    layout.append(stack)
    loading = ui.label(tr("Loading…", "正在读取…"), "small", True)
    stack.add_named(loading, "status")
    document = ui.box(True)
    reading = ui.scroll(document)
    stack.add_named(reading, "text")
    position = 0
    folder = ui.box(True, 3)
    stack.add_named(ui.scroll(folder), "folder")

    def clear(*_):
        closed.set()
        ui.clear(document)
        ui.clear(folder)

    dialog.connect("unrealize", clear)

    def valid():
        if closed.is_set() or not current() or w.edit["revision"] != revision:
            return False
        try:
            return original(w.root, project, revision, index, meta, "check", lambda: not closed.is_set(), task=task, run=run)
        except selection.ERRORS:
            return False

    def unavailable():
        clear()
        fields.hide()
        loading.set_text(tr("File changed or unavailable.", "文件已变化或无法读取。"))
        stack.set_visible_child_name("status")

    def audit():
        if closed.is_set():
            return False
        if not valid():
            unavailable()
            return False
        return True

    def load(action):
        nonlocal position
        if closed.is_set() or not current():
            return
        if action == "folder":
            position = reading.get_vadjustment().get_value()
        locate.set_sensitive(False)

        def finish(value):
            if closed.is_set():
                return
            if not value or not valid():
                unavailable()
                return
            if action == "read":
                document.append(ui.label(value, "answer", True, selectable=True))
                stack.set_visible_child_name("text")
                locate.show()
                ui.glib.timeout_add(550, audit)
            else:
                items, limited = value
                ui.clear(folder)
                folder.append(ui.label(path.rpartition("/")[0] or "/", "small", True))
                leaf = ui.label("✓  " + history.name(meta), "section", True)
                leaf.add_css_class("card")
                folder.append(leaf)
                for item in items:
                    folder.append(ui.label(item["name"] + ("/" if item["folder"] else "")))
                if limited:
                    folder.append(ui.label(tr("Showing a limited list", "仅显示部分文件"), "small"))
                back.show()
                back.grab_focus()
                stack.set_visible_child_name("folder")
                locate.hide()
            locate.set_sensitive(True)

        w.async_call(lambda: original(w.root, project, revision, index, meta, action,
                                     lambda: not closed.is_set(), task=task, run=run), finish)

    def return_to_text():
        if audit():
            locate.show()
            locate.grab_focus()
            stack.set_visible_child_name("text")
            back.hide()
            reading.get_vadjustment().set_value(position)

    locate = ui.button(tr("Show in Folder", "在文件夹中显示"), lambda: load("folder"), "folder-open")
    back = ui.button(tr("Back", "返回"), return_to_text, "go-previous")
    for button in (locate, back):
        fields.append(button)
        button.hide()
    status = ui.label("", "small", True, hexpand=True)

    def detach():
        if (dialog.get_visible() and current() and w.edit["revision"] == revision
                and not w.composing and not w.busy and detach_one(w, project, index, meta, status, tr)):
            dialog.close()

    footer = ui.box(spacing=6)
    footer.append(status)
    footer.append(ui.button(tr("Remove Attachment", "从附件移除"), detach, "list-remove"))
    layout.append(footer)
    load("read")
