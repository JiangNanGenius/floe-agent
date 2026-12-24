# SPDX-License-Identifier: MPL-2.0
"""Move one previewed file within its existing grant. Never substitute an active workspace."""

from pathlib import PurePosixPath

import reading_panel
import workspace_transfer
from files import DENY
from store import Reject


def supported(preview):
    if not preview.get("movable"):
        return False
    try:
        workspace_transfer._exclusive()
        return True
    except (OSError, Reject):
        return False


def show(browser, project, path, snapshot, current):
    w, ui = browser.window, browser.ui
    tr, gtk = ui.tr, ui.gtk
    owner = w.project, w.task
    source = PurePosixPath(path)
    layout = ui.margins(ui.box(True, 10), 18)
    title = tr("Move or rename", "移动或重命名")
    dialog, _ = w.modal(title, panel=layout, width=492, height=414)
    active = reading_panel.watch(w, ui, dialog, lambda: current() and owner == (w.project, w.task))
    layout.append(ui.label(w.project_name(browser.projects[project]) + " · " + path, "small"))
    name = gtk.Entry(text=source.name, activates_default=False)
    name.update_property([gtk.AccessibleProperty.LABEL], [tr("File name", "文件名")])
    layout.append(name)
    header = ui.box(spacing=5)
    layout.append(header)
    listing = ui.box(True, 4)
    layout.append(ui.scroll(listing))
    notice = ui.label("", "small", wrap=True)
    layout.append(notice)
    row = ui.box(spacing=8, halign=gtk.Align.END)
    layout.append(row)
    folder = browser.folder
    loaded = False
    blocked = False
    occupied = {}
    revision = 0

    def target():
        leaf = name.get_text()
        if (
            not leaf
            or DENY.search(leaf)
            or any(c in leaf for c in "/\\:")
            or not leaf.isprintable()
            or leaf.strip() != leaf
            or len(leaf.encode()) > 255
            or PurePosixPath(leaf).suffix.lower() != source.suffix.lower()
        ):
            return None
        candidate = str(PurePosixPath(folder) / leaf)
        if len(candidate.encode()) <= 1024:
            return candidate

    def update(*_):
        if blocked:
            return
        dst = target()
        collision = occupied.get(name.get_text())
        same = dst == path
        keep = collision == "file" and not same
        ok = bool(loaded and dst and not same and collision != "folder")
        move.set_visible(not keep)
        move.set_sensitive(ok and not keep)
        both.set_visible(keep)
        both.set_sensitive(ok and keep)
        if not loaded:
            return
        if not dst:
            notice.set_text(
                tr("Use a valid name and keep the extension.", "请输入有效文件名，并保留扩展名。")
            )
        elif collision == "folder":
            notice.set_text(tr("A folder has this name.", "已有同名文件夹。"))
        elif keep:
            notice.set_text(
                tr(
                    "File exists. Keep both adds a number to the incoming name.",
                    "已有同名文件。保留两份会为移入的文件添加编号。",
                )
            )
        else:
            notice.set_text("")

    def browse(dest):
        nonlocal revision, loaded, folder, occupied
        if not active() or blocked:
            return
        revision += 1
        ticket = revision
        folder = dest
        occupied = {}
        loaded = False
        update()
        ui.clear(listing)
        ui.clear(header)
        if folder:
            header.append(
                ui.button(
                    tr("Up one folder", "上一级"),
                    lambda: browse(folder.rpartition("/")[0]),
                    "go-up",
                    only=True,
                )
            )
        location = ui.label(tr("To", "移至") + "  /" + folder, hexpand=True)
        location.set_ellipsize(ui.pango.EllipsizeMode.MIDDLE)
        location.set_tooltip_text("/" + folder)
        header.append(location)
        notice.set_text(tr("Loading…", "正在读取…"))

        def finish(reply):
            nonlocal loaded
            if not active() or revision != ticket:
                return
            if not reply:
                notice.set_text(tr("Folder unavailable", "无法打开文件夹"))
                return
            for item in reply["entries"]:
                leaf = item["name"]
                occupied[leaf] = "folder" if item["folder"] else "file"
                if item["folder"]:
                    key = str(PurePosixPath(folder) / leaf)
                    listing.append(ui.button(leaf, lambda k=key: browse(k), "folder"))
            if reply["limited"]:
                listing.append(ui.label(tr("Showing a limited list", "仅显示部分文件夹"), "small"))
            elif not listing.get_first_child():
                listing.append(ui.label(tr("No subfolders", "没有子文件夹"), "small"))
            loaded = True
            update()

        w.async_call(lambda: w.call(action="compose", mode="files", projectID=project, folder=dest), finish)

    in_draft = object()
    protected = tr("Remove this attachment from unsent drafts first.", "请先从未发送草稿中移除此附件。")

    def apply(keep):
        nonlocal blocked
        dst = target()
        button = both if keep else move
        if blocked or not active() or not loaded or not dst or not button.get_sensitive():
            return
        if workspace_transfer.draft_uses(w.files, path if w.project == project else None, snapshot["stamp"][1]):
            notice.set_text(protected)
            return
        blocked = True
        layout.set_sensitive(False)
        notice.set_text(tr("Moving…", "正在移动…"))

        def work():
            try:
                result = workspace_transfer.move(w.root, project, path, snapshot, dst, keep, active)
                return result
            except Reject as exc:
                if str(exc) == "inDraft":
                    return in_draft
                if str(exc) == "unavailable":
                    return False
                raise

        def finish(result):
            if not active():
                return
            if result is in_draft:
                notice.set_text(protected)
                layout.set_sensitive(True)
                for view in (name, header, listing, row):
                    view.set_sensitive(False)
                return
            if result:
                dialog.close()
                browser.open(project, result.rpartition("/")[0], result)
                return
            # A post-rename failure is ambiguous. Require a fresh preview before any new request.
            layout.set_sensitive(True)
            for view in (name, header, listing, row):
                view.set_sensitive(False)
            notice.set_text(
                tr("Moving files is unavailable here.", "此处不支持移动文件。")
                if result is False
                else tr(
                    "Move not confirmed. Check both folders and reopen the file.",
                    "未确认移动结果，请核对两处目录并重新打开文件。",
                )
            )

        w.async_call(work, finish)

    move = ui.button(tr("Apply", "应用"), lambda: apply(False), style="primary")
    both = ui.button(tr("Keep both", "保留两份"), lambda: apply(True), style="primary")
    row.append(move)
    row.append(both)
    name.connect("changed", update)
    browse(folder)


def new_folder(browser, snapshot):
    w, ui = browser.window, browser.ui
    tr, gtk = ui.tr, ui.gtk
    project, folder, _ = snapshot
    generation = browser.generation, w.generation
    owner = w.project, w.task, w.page

    def current():
        return (generation == (browser.generation, w.generation) and owner == (w.project, w.task, w.page)
                and not w.temp and project in browser.permitted() and browser.project == project
                and browser.folder == folder and not browser.file and (not browser.fixed or w.inspector_open))

    if not current() or not browser.can_navigate(generation[0]) or (browser.batch and browser.batch.selecting):
        return
    title = tr("New Folder", "新建文件夹")
    dialog, layout = w.modal(title, width=440, height=260)
    active = reading_panel.watch(w, ui, dialog, current)
    layout.append(ui.label(w.project_name(browser.projects[project]) + " · /" + folder, "small"))
    caption = tr("Folder name", "文件夹名称")
    name = gtk.Entry(placeholder_text=caption)
    name.update_property([gtk.AccessibleProperty.LABEL], [caption])
    layout.append(name)
    notice = ui.label("", "small", wrap=True)
    layout.append(notice)
    bar = ui.box(spacing=8, halign=gtk.Align.END)
    layout.append(bar)
    bar.append(ui.button(tr("Cancel", "取消"), dialog.close))

    def valid():
        leaf = name.get_text()
        return bool(workspace_transfer.folder_name(leaf) and len((folder + "/" + leaf).encode()) <= 1024)

    def changed(*_):
        create.set_sensitive(valid())
        notice.set_text("" if valid() or not name.get_text() else tr("Choose another name.", "请换一个名称。"))

    def submit(*_):
        if not active() or not create.get_sensitive() or not valid():
            return
        leaf = name.get_text()
        dialog.set_focus(None)
        create.set_sensitive(False)
        name.set_sensitive(False)
        notice.set_text(tr("Creating…", "正在创建…"))

        def work():
            try:
                return workspace_transfer.create_folder(w.root, project, folder, snapshot, leaf, active)
            except FileExistsError:
                return False

        def finish(result):
            if not active():
                return
            if result is False:
                name.set_sensitive(True)
                name.grab_focus()
                notice.set_text(tr("Name already in use.", "该名称已被使用。"))
            elif not result:
                notice.set_text(tr("Creation not confirmed. Reload the folder.", "未确认创建结果，请刷新目录。"))
            else:
                dialog.close()
                browser.open(project, result)

        w.async_call(work, finish)

    create = ui.button(tr("Create", "创建"), submit, style="primary")
    bar.append(create)
    name.connect("changed", changed)
    name.connect("activate", submit)
    changed()
    name.grab_focus()
