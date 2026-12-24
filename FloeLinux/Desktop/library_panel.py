# SPDX-License-Identifier: MPL-2.0
"""Native-only workspace browser, search and conversation actions."""

import sqlite3
from pathlib import PurePosixPath

from store import Reject

import attachment_selection as attachments
import draft_attachment
import move_panel
import local_reading
import reading_panel
import transfer_panel
import workspace_reveal
import workspace_transfer


class Files:
    """Independent browsing roots. A task inspector cannot switch projects."""

    def __init__(self, window, ui, *, fixed=False):
        self.window, self.ui = window, ui
        self.fixed = fixed
        self.generation = 0
        self.project = None
        self.folder = ""
        self.owner = None
        self.suspended = self.file = None
        self.projects = {}
        self.attached = self.batch = self.filter = None
        self.page = ui.margins(ui.box(True, 10), 14)
        keys = ui.gtk.EventControllerKey()
        keys.set_propagation_phase(ui.gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.page.add_controller(keys)
        self.preedit = False
        self.reload = self.root_link = None

    def can_navigate(self, generation):
        w = self.window
        return (
            generation == self.generation and not self.preedit and not w.closed and not w.temp
            and self.project in self.permitted() and self.page.get_mapped()
            and (w.page == "task" and w.inspector_open and self.project == w.project
                 and self.owner == (w.project, w.task) if self.fixed else w.page == "files")
            and w.inspector.allowed()
        )

    def navigate(self, generation, folder, file=None):
        if not self.can_navigate(generation):
            return False
        self.open(self.project, folder, file)
        # Keep consecutive parent shortcuts in this pane after the focused row is removed.
        if self.reload:
            self.reload.grab_focus()
        return True

    def return_to_draft(self):
        w = self.window
        w.close_inspector()
        w.navigate("task")
        self.focus_draft()

    def focus_draft(self):
        w = self.window
        if (w.page == "task" and not w.inspector_open and self.owner == (w.project, w.task)
                and w.edit and not w.temp and not w.busy and not w.composing):
            # On compact windows the next layout tick would otherwise show the
            # composer only after GTK has dropped focus with the old file row.
            w.body.set_visible(True)
            w.input.grab_focus()

    def up(self, generation):
        if not self.folder and not self.file:
            return False
        folder = self.folder if self.file else self.folder.rpartition("/")[0]
        return self.navigate(generation, folder)

    def key(self, _event, key, _code, mods):
        ui = self.ui
        if (key not in (ui.gdk.KEY_Up, ui.gdk.KEY_KP_Up)
                or mods & ui.gtk.accelerator_get_default_mod_mask() != ui.gdk.ModifierType.ALT_MASK):
            return False
        focus = self.window.win.get_focus()
        return bool(focus and focus.is_ancestor(self.page) and self.up(self.generation))

    def activate(self, project):
        self.projects = self.permitted()
        self.owner = self.window.project, self.window.task
        if project in self.projects:
            self.open(project)
        else:
            self.choose()

    def invalidate(self):
        projects = self.permitted()
        if self.projects == projects:
            return
        previous, self.projects = self.projects, projects
        # Renaming a display label in another window cannot invalidate an
        # editor. All changes to the set of grants or their roots still do.
        if (self.file and self.project in projects and previous.keys() == projects.keys()
                and all(dict(old, name=projects[key]["name"]) == projects[key]
                        for key, old in previous.items())):
            name = self.window.project_name(projects[self.project])
            if not self.fixed:
                self.window.space_root(name)
            if self.root_link is not None:
                self.label_root(self.root_link, name)
            return
        self.choose()

    def label_root(self, button, name):
        caption = button.get_child().get_last_child()
        caption.set_text(name)
        hint = self.ui.tr("Go to Project Root", "返回项目根目录") + " · " + name
        button.set_tooltip_text(hint)
        button.update_property([self.ui.gtk.AccessibleProperty.LABEL], [hint])

    def permitted(self):
        return {p["id"]: p for p in (self.window.state or {}).get("projects", []) if p["files"]}

    def find(self):
        if self.filter is not None:
            self.filter.set_visible(True)
            self.filter.grab_focus()

    def reset(self):
        self.preedit = False
        self.reload = self.root_link = None
        self.attached = self.batch = self.filter = None
        self.generation += 1
        self.ui.clear(self.page)

    def leave(self):
        if self.batch and self.batch.selecting:
            self.batch.set_mode(False)
        if self.file:
            self.suspended = self.project, self.folder, self.file
            self.reset()

    def resume(self):
        if self.suspended:
            self.open(*self.suspended)

    def choose(self):
        self.suspended = self.file = None
        ui, tr = self.ui, self.ui.tr
        self.reset()
        self.project = None
        if not self.fixed:
            self.window.space_root(None)
        if self.fixed:
            self.page.append(ui.label(tr("File access unavailable", "无法访问项目文件"), "small", True))
            return
        self.page.append(ui.label(tr("Choose a project", "选择项目"), "title"))
        items = ui.box(True, 5)
        self.page.append(ui.scroll(items))
        for pid, p in self.projects.items():
            items.append(ui.button(self.window.project_name(p), lambda k=pid: self.open(k), "folder"))
            items.append(ui.label(p["folder"], "small", True, margin_start=14))
        if not self.projects:
            items.append(ui.label(tr("No projects allow file access.", "暂无允许访问文件的项目。"), "small", True))

    def insert_actions(self, pid, path, snapshot, preview, status, current):
        ui, w, tr = self.ui, self.window, self.ui.tr
        task, generation = w.task, w.generation
        value = snapshot["content"]

        office = snapshot["view"]["kind"] != "text"
        run = w.snapshot.get("run") if task and w.snapshot else None

        def can_quote():
            t = w.snapshot
            return not task or (t and t.get("queueFront") and not t.get("nextTask")
                                and not t.get("modelChanged") and not t.get("recoveringAnswer"))

        def allowed():
            if not (current() and not w.temp and not w.busy and w.edit and generation == w.generation
                    and self.owner == (pid, task) == (w.project, w.task) and w.input.get_editable()):
                return False
            if not task:
                return attachments.allowed(w, pid)
            t = w.snapshot
            return (t and t.get("id") == task and t.get("run") == run and not t.get("archived")
                    and not t.get("goal") and (not office or can_quote()))

        if not allowed() or snapshot["view"]["truncated"] or not value.strip():
            return
        if office:
            try:
                local_reading.office_quote(path, snapshot["view"])
            except (Reject, ValueError):
                status.set_text(tr("No text available to quote safely.", "没有可安全引用的正文。"))
                return
        bar = ui.box(spacing=4, homogeneous=True)
        self.page.insert_child_after(bar, status.get_prev_sibling())

        def append(selected, quote=False):
            if (not allowed() or not w.inspector.allowed() or not bar.get_sensitive()
                    or not bar.get_mapped() or not w.flush(timeout=0.025)):
                return
            if quote and not can_quote():
                return
            if selected:
                found, start, end = preview.get_selection_bounds()
                if not found or not value[start:end].strip():
                    hint = tr("Select text first", "请先选择文字")
                    if status.get_text() != hint:
                        status.set_text(hint)

                        # Gtk.Label has no selection-change signal. Watch only this hint.
                        deadline = ui.glib.get_monotonic_time() + 3_000_000

                        def clear_hint():
                            if not current() or not bar.get_mapped() or status.get_text() != hint:
                                return False
                            found, a, b = preview.get_selection_bounds()
                            if ui.glib.get_monotonic_time() < deadline and (not found or not value[a:b].strip()):
                                return True
                            status.set_text("")
                            return False

                        ui.glib.timeout_add(150, clear_hint)
                    return
            else:
                start, end = 0, len(value)
            span = None if office else (start, end)
            saved = w.edit.copy()
            try:
                if quote:
                    local_reading.quote_change(path, snapshot["view"], saved, span)
                elif len(local_reading.appended(saved["content"], value[start:end]).encode()) > 16384:
                    raise ValueError()
            except (Reject, ValueError) as exc:
                if isinstance(exc, Reject) and str(exc) != "tooLarge":
                    status.set_text(tr("No text available to quote safely.", "没有可安全引用的正文。"))
                    return
                status.set_text(tr("Draft too long to insert.", "插入后草稿过长。"))
                return
            bar.set_sensitive(False)
            status.set_text(tr("Checking…", "正在核对…"))

            def finish(matches):
                if not current():
                    return
                bar.set_sensitive(True)
                try:
                    if (not matches or not allowed() or not bar.get_mapped() or not w.inspector.allowed()
                            or saved != w.edit or saved != w.draft_values()):
                        raise ValueError()
                    if selected and tuple(preview.get_selection_bounds()) != (True, start, end):
                        raise ValueError()
                    if quote:
                        if not can_quote():
                            raise ValueError()
                        row = local_reading.append_quote(w.root, pid, task, run, path, snapshot, saved, span)
                    else:
                        row = local_reading.append_preview(w.root, pid, task, path, snapshot, (start, end), saved)
                except (OSError, ValueError, sqlite3.Error, Reject):
                    status.set_text(tr("Not inserted. Check the file, draft and access.", "未插入，请核对文件、草稿和权限。"))
                    return
                w.edit = w.saved_selection = None
                # Append in place. Replacing the buffer would release the X11 PRIMARY
                # selection and can collapse the restored range on a later callback.
                w.buf.insert(w.buf.get_end_iter(), row["content"][len(saved["content"]):])
                w.buf.select_range(w.buf.get_iter_at_offset(row["cursor"]), w.buf.get_iter_at_offset(row["anchor"]))
                w.edit, w.persisted_operation = row, row["operationID"]
                w.close_inspector()
                w.navigate("task")
                w.input.grab_focus()

            w.async_call(lambda: local_reading.matches_preview(w.root, pid, path, snapshot["stamp"]), finish)

        def action(parent, caption, selected, quote=False, menu=None):
            def activate():
                if menu:
                    menu.popdown()
                append(selected, quote)

            button = ui.button(caption, activate)
            button.set_focus_on_click(False)
            if quote and task and not office and self.fixed:
                button.add_css_class("composer-control")
            parent.append(button)

        if office:
            if task:
                action(bar, tr("Append selection", "追加选文"), True)
            action(bar, tr("Quote Body", "引用正文"), False, True)
            return

        if can_quote():
            action(bar, tr("Quote selection", "引用选文"), True, True)
            action(bar, tr("Quote full text", "引用全文"), False, True)
            if self.fixed:
                self.keep_selection(preview)
        if task:
            options = bar
            menu = None
            if can_quote():
                bar.set_homogeneous(False)
                for button in (bar.get_first_child(), bar.get_last_child()):
                    button.set_hexpand(True)
                options = ui.box(True, 2)
                menu = ui.gtk.MenuButton(icon_name="view-more-symbolic")
                menu.add_css_class("message-more")
                name = tr("Append without quoting", "原样追加")
                menu.set_tooltip_text(name)
                menu.update_property([ui.gtk.AccessibleProperty.LABEL], [name])
                menu.set_popover(ui.gtk.Popover(child=options))
                bar.append(menu)
            action(options, tr("Append selection", "追加选文"), True, menu=menu)
            action(options, tr("Append full text", "追加全文"), False, menu=menu)

    def keep_selection(self, preview):
        # X11 PRIMARY can clear the draft selection when the user selects
        # text in the inspector. Track the range only while the editor is unfocused.
        w = self.window
        mark = focus = None

        def restore():
            if mark and w.saved_selection is mark:
                w.saved_selection = None
                if not w.closed and w.edit and w.edit["operationID"] == mark[0]:
                    w.buf.select_range(w.buf.get_iter_at_offset(mark[1]), w.buf.get_iter_at_offset(mark[2]))

        def sync(*_):
            nonlocal mark
            if w.input.has_focus():
                restore()
            elif w.edit and not w.saved_selection and w.buf.get_has_selection():
                row = w.draft_values()
                mark = w.saved_selection = (row["operationID"], row["cursor"], row["anchor"])

        def enter(*_):
            nonlocal focus
            focus = w.input.connect("notify::has-focus", sync)
            sync()

        def leave(*_):
            nonlocal focus
            if focus is not None:
                w.input.disconnect(focus)
                focus = None
            restore()

        preview.connect("map", enter)
        preview.connect("unmap", leave)
        if preview.get_mapped():
            enter()

    def picture(self, pid, path, status, current):
        w, ui = self.window, self.ui
        tr = ui.tr

        def show(result):
            if not current():
                return
            if result is None:
                status.set_text(tr("Cannot preview. Check access, image size and Pillow.",
                                   "无法预览，请检查权限、图片大小和 Pillow。"))
                return
            stamp, (width, height), (tw, th), pixels = result

            def valid():
                if not current():
                    return False
                try:
                    local_reading.check_picture(w.root, pid, path, stamp)
                    return True
                except attachments.ERRORS:
                    return False

            changed = tr("Image changed or unavailable. Reload to check.", "图片已变化或不可用，请重新加载。")
            if not valid():
                status.set_text(changed)
                return
            texture = ui.gdk.MemoryTexture.new(tw, th, ui.gdk.MemoryFormat.R8G8B8A8,
                                               ui.glib.Bytes.new(pixels), 4 * tw)
            picture = ui.gtk.Picture(paintable=texture, can_shrink=True, vexpand=True, hexpand=True)
            picture.set_alternative_text(PurePosixPath(path).name)
            self.page.insert_child_after(picture, status.get_prev_sibling())
            status.set_text(f"{width} × {height} · {local_reading.picture_type(path)}")

            def audit():
                if valid():
                    return True
                picture.set_paintable(None)
                status.set_text(changed)
                return False

            ui.glib.timeout_add(650, audit)

        w.async_call(lambda: local_reading.read_picture(w.root, pid, path, current), show)

    def open(self, pid, folder="", file=None, *, saved_copy=None):
        ui, w, tr = self.ui, self.window, self.ui.tr
        if pid not in self.permitted() or (self.fixed and pid != w.project):
            self.projects = self.permitted()
            self.choose()
            return
        self.reset()
        opening = w.page, w.project, w.task, w.generation
        self.suspended, self.file = None, file
        self.project, self.folder = pid, folder
        generation = self.generation
        row = ui.box(spacing=4)
        self.page.append(row)
        name = w.project_name(self.projects[pid])
        if not self.fixed:
            w.space_root(name)
        if folder or file:
            caption = tr("Back", "返回") if file else tr("Enclosing Folder", "上一级")
            up = ui.button(caption, lambda: self.up(generation), "go-previous" if file else "go-up", only=True)
            if not file:
                up.set_tooltip_text(caption + "  Alt+↑")
            up.set_focus_on_click(False)
            row.append(up)
            root = ui.button(name, lambda: self.navigate(generation, ""))
            root.set_focus_on_click(False)
            caption = root.get_child().get_last_child()
            caption.set_max_width_chars(12)
            caption.add_css_class("link-label")
            self.root_link = root
            self.label_root(root, name)
            row.append(root)
            row.append(ui.box(hexpand=True) if self.fixed else ui.label("›", "small"))
        elif self.fixed:
            row.append(ui.label(tr("Files", "文件"), "title"))
        relative = file or folder or "/"
        location = ui.label(relative, "small", hexpand=True)
        location.set_tooltip_text(relative)
        location.set_ellipsize(ui.pango.EllipsizeMode.MIDDLE)
        # The 280–340 px inspector also holds close, refresh and preview actions.
        if self.fixed and (folder or file):
            self.page.append(location)
        else:
            row.append(location)
        self.reload = ui.button(tr("Reload", "重新加载"), lambda: self.navigate(generation, folder, file),
                                "view-refresh", only=True)
        row.append(self.reload)
        if self.fixed:
            def close_files():
                if self.can_navigate(generation):
                    w.close_inspector()
                    self.focus_draft()

            row.append(ui.button(tr("Close files", "关闭文件"), close_files, "window-close", only=True))
        if not file:
            self.filter = ui.gtk.SearchEntry(placeholder_text=tr("Filter this folder", "筛选当前文件夹"), visible=False)
            self.page.append(self.filter)

            def composing(_entry, value):
                if generation == self.generation:
                    self.preedit = bool(value)

            self.filter.get_delegate().connect("preedit-changed", composing)
        content = ui.box(True, 4)
        listing = ui.scroll(content)
        self.page.append(listing)
        if self.fixed and not file and self.owner == (pid, None):
            self.attached = ui.box(spacing=5)
            self.page.append(self.attached)
            draft_attachment.menu(self)
        status = ui.label(tr("Loading…", "正在读取…"), "small", True)
        self.page.append(status)

        def current():
            return (
                not w.closed
                and generation == self.generation
                and pid in self.permitted()
                and (not file or (w.page == "task" and w.inspector_open if self.fixed else w.page == "files"))
            )

        if file and local_reading.picture_type(file):
            listing.hide()
            self.picture(pid, file, status, lambda: current() and opening == (
                w.page, w.project, w.task, w.generation))
            return

        scoped = self.owner == (pid, None) and attachments.allowed(w, pid)

        def show(reply):
            if not current():
                return
            if not reply:
                status.set_text(
                    tr(
                        "Cannot open. Check access and format (text 128 KiB, Office 16 MiB).",
                        "无法预览，请检查权限和格式（文本 128 KiB，Office 16 MiB）。",
                    )
                    if file
                    else tr("Folder unavailable", "无法打开文件夹")
                )
                return
            status.set_text("")
            if file:
                value = reply["content"]

                view = reply["view"]
                if view["notice"]:
                    content.append(ui.label(view["notice"].split(" / ")[-1 if ui.zh else 0], "small", True))
                if not view["truncated"] and any(f["editable"] for f in view["fields"]):
                    content.append(
                        ui.button(
                            tr("Edit a copy", "编辑副本"),
                            lambda: reading_panel.copy_editor(self, pid, file, reply, current),
                            "document-save-as",
                        )
                    )
                owner = w.project, w.task, w.generation

                def same_preview():
                    return (current() and not w.temp and owner == (w.project, w.task, w.generation)
                            and self.file == file and self.folder == folder and self.project == pid)

                if saved_copy and opening == (w.page, *owner):
                    if workspace_reveal.matches(saved_copy, pid, file, reply["stamp"]):
                        content.prepend(workspace_reveal.open_with(
                            w, ui, self.projects[pid], saved_copy, status, same_preview))
                    else:
                        status.set_text(tr("The saved copy changed.", "另存的副本已变更。"))

                def duplicate():
                    if not same_preview() or not copy.get_sensitive() or not w.inspector.allowed():
                        return
                    copy.set_sensitive(False)
                    status.set_text(tr("Copying…", "正在复制…"))

                    def finish(target):
                        if not same_preview():
                            return
                        if target:
                            self.open(pid, folder, target)
                        else:
                            status.set_text(tr("Copy not confirmed. Reload the folder.",
                                               "未确认复制结果，请刷新目录。"))

                    suffix = tr("copy", "副本")
                    w.async_call(lambda: local_reading.duplicate_document(
                        w.root, pid, file, reply, suffix, same_preview), finish)

                copy = ui.button(tr("Duplicate", "制作副本"), duplicate, "edit-copy")
                content.append(copy)
                reveal_status = ui.label("", "small", True, visible=False)
                content.append(
                    workspace_reveal.button(
                        w, ui, self.projects[pid], reveal_status, path=file, stamp=reply["stamp"], current=current
                    )
                )
                content.append(reveal_status)
                if transfer_panel.supported(reply):
                    def transfer():
                        if current():
                            transfer_panel.show(self, pid, file, reply, current)

                    content.append(ui.button(tr("Move or rename", "移动或重命名"), transfer, "folder"))
                preview = ui.label(value or tr("Empty file", "空文件"), "answer", True, selectable=True)
                content.append(preview)
                self.insert_actions(pid, file, reply, preview, status, current)
                if value:
                    row.append(
                        ui.button(
                            tr("Copy", "复制"), lambda: w.win.get_clipboard().set(value), "edit-copy", only=True
                        )
                    )
                if scoped and reply.get("attachment") and opening == (w.page, *owner):
                    draft_attachment.file_action(self, row, status, pid, file, reply, same_preview)
                return
            if reply["limited"]:
                status.set_text(tr("Showing a limited list", "仅显示部分文件"))
            elif not reply["entries"]:
                status.set_text(tr("No accessible files", "暂无可访问文件"))
            batch = None
            if scoped and attachments.allowed(w, pid) and reply.get("selection") and reply["selection"][3]:
                def live():
                    return (current() and self.owner == (pid, None) and w.inspector.allowed()
                            and (w.page == "task" and w.inspector_open if self.fixed else w.page == "files"))

                def done():
                    w.close_inspector()
                    if w.page == "task":
                        w.render()
                    else:
                        w.navigate("task")

                self.batch = batch = attachments.Selection(w, ui, reply["selection"], status, live, done)
                self.page.insert_child_after(batch.bar, listing)
            if reply.get("newFolder"):
                def create():
                    if current():
                        transfer_panel.new_folder(self, reply["newFolder"])

                button = ui.button(tr("New Folder", "新建文件夹"), create, "folder-new", only=True)
                row.insert_child_after(button, self.reload.get_prev_sibling())
                if batch:
                    batch.toggle = lambda selecting: button.set_sensitive(not selecting)
            entries = []
            for item in reply["entries"]:
                path = str(PurePosixPath(folder) / item["name"])
                go = (
                    (lambda p=path: self.navigate(generation, p))
                    if item["folder"]
                    else (lambda p=path: self.navigate(generation, folder, p))
                )
                if batch and not item["folder"]:
                    entry = batch.row(path, item["name"], go)
                else:
                    entry = ui.button(item["name"], go, "folder" if item["folder"] else "text-x-generic")
                entries.append((item["name"].casefold(), entry))
                content.append(entry)

            def filter_rows(search):
                key = search.get_text().strip().casefold()
                for name, entry in entries:
                    entry.set_visible(key in name)
                if batch:
                    batch.filtered()
                empty.set_visible(bool(key and entries) and not any(key in name for name, _ in entries))

            def stop(search):
                search.set_text("")
                search.hide()
                row.get_last_child().grab_focus()

            empty = ui.label(tr("No matching files", "没有匹配的文件"), "small", visible=False)
            content.append(empty)
            self.filter.connect("changed", filter_rows)
            self.filter.connect("stop-search", stop)
            filter_rows(self.filter)

        if file:
            w.async_call(lambda: local_reading.read_document(w.root, pid, file, current), show)
            return
        req = dict(mode="files", folder=folder)
        def load():
            try:
                snapshot = workspace_transfer.capture_folder(w.root, pid, folder)
            except (OSError, Reject, sqlite3.Error, ValueError):
                snapshot = None
            reply = w.call(action="compose", projectID=pid, **req)
            if snapshot and reply:
                reply["newFolder"] = snapshot
            return attachments.listing(w.root, pid, folder, reply) if scoped else reply

        w.async_call(load, show)


class Library:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui

    def space(self, project=None):
        if not self.w.busy and self.w.flush():
            self.w.open_space(project)

    def menu(self, *, project=None, task=None):
        w, ui, tr = self.w, self.ui, self.ui.tr
        if task and w.center and w.selection.editing:
            return
        if w.busy or not w.flush():
            return
        def current_project():
            return not project or any(
                all(row.get(k) == project.get(k) for k in ("id", "name", "folder", "files"))
                for row in (w.state or {}).get("projects", [])
            )

        if not current_project():
            return
        title = w.project_name(project) if project else task["title"]
        dialog, col = w.modal(" ".join(title.split()), height=370, width=440)

        def leave(fn):
            if not dialog.get_visible() or w.busy:
                return
            dialog.close()
            if current_project():
                fn()

        def apply(change, value=None):
            if not dialog.get_visible() or w.busy or not w.flush():
                return
            if change == "restore" and task and w.center:
                dialog.close()
                w.selection.restore_one(task)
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
                status = ui.label("", "small", True, visible=False)
                col.append(workspace_reveal.button(w, ui, project, status, dialog=dialog))
                col.append(status)
            col.append(ui.button(tr("New task", "新建任务"), lambda: leave(lambda: w.recovery.new(pid)), "list-add"))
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
            if move_panel.available(w, task):
                col.append(ui.button(tr("Move to Workspace…", "移到工作区…"),
                                     lambda: leave(lambda: move_panel.present(w, ui, task)), "folder"))
            if reading_panel.allowed(w, task["projectID"]):
                col.append(
                    ui.button(
                        tr("Export conversation", "导出会话"),
                        lambda: leave(lambda: reading_panel.save_thread(w, ui, task)),
                        "document-save-as",
                    )
                )
            if task["canStop"]:
                col.append(
                    ui.button(tr("Stop", "停止"), lambda: leave(lambda: self.stop(task)), "media-playback-stop")
                )
            if task["canRemove"] or (task["archived"] and not w.center):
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
        if task.get("goalState"):
            w.goals.stop_from_row(task)
            return
        path = "/api/tasks/" + task["id"] + "/stop"
        w.async_call(lambda: w.api(path, dict(operationID=uid())), lambda _: w.refresh())

    def search(self, current=False):
        ui, w, tr = self.ui, self.w, self.ui.tr
        if current:
            if w.page == "center":
                w.center_find.grab_focus()
                return
            if w.page == "tools" and w.tools:
                w.tools.search.grab_focus()
                return
            if w.page == "files":
                w.space_files.find()
                return
            if w.page == "creative" and w.art:
                entry = getattr(w.art, "filter", None)
                if entry and entry.get_mapped():
                    entry.grab_focus()
                    return
            if w.page == "task":
                focus = w.win.get_focus()
                browser = w.inspector.browser if w.inspector_open else None
                if browser and (w.compact_detail or (focus and focus.is_ancestor(browser.page))):
                    browser.find()
                    return
                if w.inspector_open and not w.inspector.bound and (w.compact_detail or (focus and focus.is_ancestor(w.task_files.page))):
                    w.task_files.find()
                    return
                if w.task:
                    if w.reader.current():
                        w.reader.entry.grab_focus()
                    elif w.snapshot and w.snapshot["id"] == w.task and w.snapshot["projectID"] == w.project:
                        w.reader.show()
                    return
        # A global lookup is independent of any scoped center or suspended conversation.
        title = tr("Find tasks", "查找任务")
        dialog, col = w.modal(title, width=610, height=490)
        entry = ui.gtk.SearchEntry(placeholder_text=title)
        entry.connect("stop-search", lambda *_: dialog.close())
        col.append(entry)
        hits = ui.box(True, 5)
        col.append(hits)
        generation = 0
        projects = {p["id"]: w.project_name(p) for p in (w.state or {}).get("projects", [])}

        def lookup(offset=0):
            nonlocal generation
            if not offset:
                generation += 1
                ui.clear(hits)
            version = generation
            query = entry.get_text()

            def show(reply):
                if not dialog.get_visible() or generation != version or entry.get_text() != query:
                    return
                if not reply:
                    hits.append(ui.label(tr("Search unavailable", "无法搜索"), "small"))
                    return
                for item in reply["hits"]:
                    pid = item["projectID"]
                    if not w.state or not w.scope_available(w.state, pid):
                        continue

                    def go(p=pid, t=item["id"]):
                        if (not dialog.get_visible() or version != generation or entry.get_text() != query
                                or not w.state or not w.scope_available(w.state, p)):
                            return
                        dialog.close()
                        w.select(p, t, history=True)
                        selected = w.generation

                        def highlight():
                            if w.closed or selected != w.generation or w.task != t or w.project != p or w.page != "task":
                                return False
                            if w.snapshot:
                                w.reader.show(query, t)
                                return False
                            return w.loading

                        if query.strip():
                            ui.glib.timeout_add(100, highlight)

                    b = ui.button(item["title"], go)
                    line = ui.box(True, 4)
                    scope_name = projects.get(pid) if pid is not None else tr("No project", "无项目")
                    if not scope_name:
                        continue
                    line.append(ui.label(scope_name + " · " + " ".join(item["title"].split())))
                    excerpt = " ".join(item["excerpt"].split())
                    if excerpt != " ".join(item["title"].split()):
                        line.append(ui.label(excerpt, "small"))
                    b.set_child(line)
                    hits.append(b)
                if reply["offset"] is not None:

                    def more():
                        if version != generation or entry.get_text() != query:
                            return
                        hits.remove(load)
                        lookup(reply["offset"])

                    load = ui.button(tr("Load more", "加载更多"), more, "go-down")
                    hits.append(load)
                elif not hits.get_first_child():
                    hits.append(ui.label(tr("No matching tasks", "没有匹配的任务"), "small"))

            w.async_call(
                lambda: w.call(
                    action="compose", mode="search", query=query, offset=offset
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
