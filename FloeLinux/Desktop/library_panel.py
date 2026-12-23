# SPDX-License-Identifier: MPL-2.0
"""Native-only workspace browser, search and conversation actions."""

from pathlib import PurePosixPath


class Space:
    def __init__(self, window, ui, project=None):
        from toolbox_panel import Toolbox

        self.window, self.ui = window, ui
        self.generation = 0
        self.project = None
        self.folder = ""
        self.owner = (window.project, window.task)
        self.projects = self.permitted()
        tr, gtk = ui.tr, ui.gtk
        shell = ui.box(True)
        bar = ui.box(spacing=4, halign=gtk.Align.CENTER)
        bar.add_css_class("toolbar")
        shell.append(bar)
        self.pages = gtk.Stack(vexpand=True, hhomogeneous=False, vhomogeneous=False)
        shell.append(self.pages)
        self.dialog, _ = window.modal(
            tr("Space", "空间"),
            panel=shell,
            width=min(870, window.win.get_width() - 24),
            height=min(645, window.win.get_height() - 24),
        )
        self.page = ui.margins(ui.box(True, 10), 16)
        self.pages.add_named(self.page, "files")
        self.tools = Toolbox(window, ui, self.dialog)
        self.pages.add_named(self.tools.layout, "tools")
        tabs = []

        def switch(index):
            self.pages.set_visible_child_name(("files", "tools")[index])
            for i, b in enumerate(tabs):
                (b.add_css_class if i == index else b.remove_css_class)("selected")

        for i, (name, icon) in enumerate(
            ((tr("Files", "文件"), "folder"), (tr("Toolbox", "工具箱"), "applications-utilities"))
        ):
            item = ui.button(name, lambda index=i: switch(index), icon)
            tabs.append(item)
            bar.append(item)
        switch(0)
        if project in self.projects:
            self.open(project)
        else:
            self.choose()

        def watch():
            if not self.dialog.get_visible():
                return False
            if self.permitted() != self.projects:
                self.projects = self.permitted()
                self.choose()
            return True

        ui.glib.timeout_add(250, watch)

    def permitted(self):
        return {p["id"]: p for p in (self.window.state or {}).get("projects", []) if p["files"]}

    def reset(self):
        self.generation += 1
        self.ui.clear(self.page)

    def choose(self):
        ui, tr = self.ui, self.ui.tr
        self.reset()
        self.project = None
        self.page.append(ui.label(tr("Choose a project", "选择项目"), "title"))
        items = ui.box(True, 5)
        self.page.append(ui.scroll(items))
        for pid, p in self.projects.items():
            items.append(ui.button(self.window.project_name(p), lambda k=pid: self.open(k), "folder"))
            items.append(ui.label(p["folder"], "small", True, margin_start=14))
        if not self.projects:
            items.append(ui.label(tr("No projects allow file access.", "暂无允许访问文件的项目。"), "small", True))

    def open(self, pid, folder="", file=None):
        ui, w, tr = self.ui, self.window, self.ui.tr
        if pid not in self.permitted():
            self.projects = self.permitted()
            self.choose()
            return
        self.reset()
        self.project, self.folder = pid, folder
        generation = self.generation
        row = ui.box(spacing=4)
        self.page.append(row)
        back = (
            (lambda: self.open(pid, folder))
            if file
            else (lambda: self.open(pid, folder.rpartition("/")[0]))
            if folder
            else self.choose
        )
        row.append(ui.button(tr("Back", "返回"), back, "go-previous", only=True))
        row.append(ui.button(w.project_name(self.projects[pid]), self.choose, "folder"))
        row.append(ui.label(file or folder or "/", "small", hexpand=True))
        row.append(
            ui.button(tr("Reload", "重新加载"), lambda: self.open(pid, folder, file), "view-refresh", only=True)
        )
        content = ui.box(True, 4)
        self.page.append(ui.scroll(content))
        status = ui.label(tr("Loading…", "正在读取…"), "small", True)
        self.page.append(status)

        def current():
            return self.dialog.get_visible() and generation == self.generation and pid in self.permitted()

        def show(reply):
            if not current():
                return
            if not reply:
                status.set_text(
                    tr(
                        "Cannot preview. Choose a readable UTF-8 file up to 128 KiB.",
                        "无法预览，请选择可读的 UTF-8 文本，最大 128 KiB。",
                    )
                    if file
                    else tr("Folder unavailable", "无法打开文件夹")
                )
                return
            status.set_text("")
            if file:
                value = reply["content"]
                content.append(ui.label(value or tr("Empty file", "空文件"), "answer", True, selectable=True))
                if value:
                    row.append(
                        ui.button(
                            tr("Copy", "复制"), lambda: w.win.get_clipboard().set(value), "edit-copy", only=True
                        )
                    )
                if (
                    reply.get("attachment")
                    and pid == w.project
                    and self.owner == (w.project, w.task)
                    and w.edit
                    and not w.task
                    and len(w.files) < 4
                    and not any(m["path"] == file for m in w.files)
                ):
                    meta = reply["attachment"]

                    def attach():
                        if (
                            not current()
                            or self.owner != (w.project, w.task)
                            or not w.edit
                            or w.busy
                            or len(w.files) >= 4
                            or any(m["path"] == file for m in w.files)
                            or sum(m["size"] for m in w.files) + meta["size"] > 65536
                        ):
                            status.set_text(tr("Cannot attach to this draft", "无法附到当前草稿"))
                            return
                        w.files.append(meta)
                        w.changed()
                        w.render()
                        self.dialog.close()

                    row.append(ui.button(tr("Attach to draft", "附到草稿"), attach, "mail-attachment", only=True))
                    status.set_text(tr("Attachments go to the model when you send.", "发送时，附件会交给模型。"))
                return
            if reply["limited"]:
                status.set_text(tr("Showing a limited list", "仅显示部分文件"))
            elif not reply["entries"]:
                status.set_text(tr("No accessible files", "暂无可访问文件"))
            for item in reply["entries"]:
                path = str(PurePosixPath(folder) / item["name"])
                go = (
                    (lambda p=path: self.open(pid, p))
                    if item["folder"]
                    else (lambda p=path: self.open(pid, folder, p))
                )
                content.append(ui.button(item["name"], go, "folder" if item["folder"] else "text-x-generic"))

        req = dict(mode="preview", path=file) if file else dict(mode="files", folder=folder)
        w.async_call(lambda: w.call(action="compose", projectID=pid, **req), show)


class Library:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui

    def space(self, project=None):
        if not self.w.busy and self.w.flush():
            Space(self.w, self.ui, project)

    def menu(self, *, project=None, task=None):
        w, ui, tr = self.w, self.ui, self.ui.tr
        if w.busy or not w.flush():
            return
        title = w.project_name(project) if project else task["title"]
        dialog, col = w.modal(" ".join(title.split()), height=370, width=440)

        def leave(fn):
            dialog.close()
            fn()

        def apply(change, value=None):
            if w.busy or not w.flush():
                return
            if project:
                req = dict(mode="renameProject", projectID=project["id"], name=value, previous=project["name"])
            else:
                req = dict(
                    mode="organize",
                    task=task["id"],
                    thread=task["thread"],
                    run=task["run"],
                    projectID=task["projectID"],
                    metadata=task["metadata"],
                    change=change,
                    name=value,
                    confirmed=change == "delete",
                )
            w.busy = True
            w.generation += 1
            dialog.set_focus(None)
            col.set_sensitive(False)

            def finish(reply):
                w.busy = False
                if not reply:
                    if dialog.get_visible():
                        col.set_sensitive(True)
                        col.append(
                            ui.label(
                                tr(
                                    "Could not save. Check the name and task status.",
                                    "未保存，请核对名称与任务状态。",
                                ),
                                "small",
                                True,
                            )
                        )
                else:
                    dialog.close()
                    if (
                        task
                        and change in ("delete", "archive")
                        and w.snapshot
                        and w.snapshot["thread"] == task["thread"]
                    ):
                        w.edit = None
                        w.select(task["projectID"])
                w.refresh()

            w.async_call(lambda: w.call(action="compose", **req), finish)

        def rename():
            ui.clear(col)
            entry = ui.gtk.Entry(text=project["name"] if project else title, max_length=256)
            entry.update_property([ui.gtk.AccessibleProperty.LABEL], [tr("Name", "名称")])
            col.append(entry)
            save = ui.button(tr("Save", "保存"), lambda: apply("rename", entry.get_text()), style="primary")
            col.append(save)
            entry.connect("activate", lambda *_: save.emit("clicked") if col.get_sensitive() else None)
            entry.grab_focus()
            entry.select_region(0, -1)

        def confirm():
            ui.clear(col)
            col.append(
                ui.label(
                    tr(
                        "Permanently delete this conversation and its drafts? Project files are kept.",
                        "永久删除此会话和草稿？项目文件会保留。",
                    ),
                    wrap=True,
                )
            )
            col.append(ui.button(tr("Cancel", "取消"), dialog.close))
            col.append(ui.button(tr("Delete permanently", "永久删除"), lambda: apply("delete"), "edit-delete"))

        if project:
            pid = project["id"]
            col.append(
                ui.button(tr("Project tasks", "项目任务"), lambda: leave(lambda: w.show_center(pid)), "view-list")
            )
            if project["files"]:
                col.append(
                    ui.button(tr("Browse files", "浏览文件"), lambda: leave(lambda: self.space(pid)), "folder")
                )
            col.append(ui.button(tr("New task", "新建任务"), lambda: leave(lambda: w.select(pid)), "list-add"))
        else:
            pin = task["pinned"]
            col.append(
                ui.button(
                    tr("Unpin", "取消置顶") if pin else tr("Pin", "置顶"),
                    lambda: apply("unpin" if pin else "pin"),
                    "view-pin",
                )
            )
        col.append(ui.button(tr("Rename", "重命名"), rename, "document-edit"))
        if task:
            if task["canStop"]:
                col.append(
                    ui.button(tr("Stop", "停止"), lambda: leave(lambda: self.stop(task)), "media-playback-stop")
                )
            if task["archived"] or task["canRemove"]:
                archived = task["archived"]
                col.append(
                    ui.button(
                        tr("Restore", "恢复") if archived else tr("Archive", "归档"),
                        lambda: apply("restore" if archived else "archive"),
                        "folder",
                    )
                )
            if task["canRemove"]:
                col.append(ui.button(tr("Delete", "删除"), confirm, "edit-delete"))

    def stop(self, task):
        from store import uid

        w = self.w
        path = "/api/tasks/" + task["id"] + "/stop"
        w.async_call(lambda: w.api(path, dict(operationID=uid())), lambda _: w.refresh())

    def search(self, current=False):
        ui, w, tr = self.ui, self.w, self.ui.tr
        thread = w.snapshot["thread"] if current and w.snapshot else None
        scope = w.project if thread else w.center_scope if w.center else None
        title = tr("Find in conversation", "查找当前会话") if thread else tr("Find tasks", "查找任务")
        dialog, col = w.modal(title, width=610, height=490)
        entry = ui.gtk.SearchEntry(placeholder_text=title)
        col.append(entry)
        hits = ui.box(True, 5)
        col.append(hits)
        generation = 0
        projects = {p["id"]: w.project_name(p) for p in (w.state or {}).get("projects", [])}

        def lookup(offset=0):
            nonlocal generation
            generation += 1
            version = generation
            query = entry.get_text()
            if not offset:
                ui.clear(hits)

            def show(reply):
                if not dialog.get_visible() or generation != version or entry.get_text() != query:
                    return
                if not reply:
                    hits.append(ui.label(tr("Search unavailable", "无法搜索"), "small"))
                    return
                for item in reply["hits"]:
                    pid = item["projectID"]
                    if pid not in projects:
                        continue

                    def go(p=pid, t=item["id"]):
                        dialog.close()
                        w.select(p, t, history=True)

                    b = ui.button(item["title"], go)
                    line = ui.box(True, 4)
                    line.append(ui.label(projects[pid] + " · " + " ".join(item["title"].split())))
                    line.append(ui.label(" ".join(item["excerpt"].split()), "small"))
                    b.set_child(line)
                    hits.append(b)
                if reply["offset"] is not None:

                    def more():
                        hits.remove(load)
                        lookup(reply["offset"])

                    load = ui.button(tr("Load more", "加载更多"), more, "go-down")
                    hits.append(load)
                elif not hits.get_first_child():
                    hits.append(ui.label(tr("No matching tasks", "没有匹配的任务"), "small"))

            w.async_call(
                lambda: w.call(
                    action="compose", mode="search", query=query, offset=offset, thread=thread, projectID=scope
                ),
                show,
            )

        def watch():
            if not dialog.get_visible():
                return False
            if projects.keys() != {p["id"] for p in (w.state or {}).get("projects", [])}:
                dialog.close()
                return False
            return True

        ui.glib.timeout_add(250, watch)
        entry.connect("search-changed", lambda *_: lookup())
        entry.grab_focus()
        lookup()
