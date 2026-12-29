# SPDX-License-Identifier: MPL-2.0
"""Native-only workspace browser, search and conversation actions."""

import sqlite3
from pathlib import PurePosixPath

from store import Reject

import attachment_selection as attachments
import draft_attachment
import library
import move_panel
import local_reading
import reading_panel
import transfer_panel
import workspace_reveal
import workspace_transfer


def parent_shortcut(gdk, key, mods):
    return key in (gdk.KEY_Up, gdk.KEY_KP_Up) and mods == gdk.ModifierType.ALT_MASK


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
        self.last_copy_locations = None
        self.projects = {}
        self.directory_key = self.preview_filter = None
        self.attached = self.batch = self.filter = None
        self.page = ui.margins(ui.box(True, 10), 14)
        keys = ui.gtk.EventControllerKey()
        keys.set_propagation_phase(ui.gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.page.add_controller(keys)
        self.preedit = False
        self.reload = self.root_link = self.new_folder = None

    def can_navigate(self, generation):
        w = self.window
        return (
            generation == self.generation and not self.preedit and not w.closed and not w.temp
            and self.project in self.permitted() and self.page.get_mapped()
            and (w.page == "task" and w.inspector_open and self.project == w.project
                 and self.owner == (w.project, w.task) if self.fixed else w.page == "files")
            and w.inspector.allowed()
        )

    def filter_source(self):
        # Space activates its project before the page switch, independently
        # of the composer project. Bind both, including the current run.
        w = self.window
        run = w.snapshot.get("run") if w.task and w.snapshot else None
        root = self.permitted().get(self.project, {}).get("folder")
        return w.project, w.task, w.generation, run, self.project, root, self.folder

    def listing_bookmark(self, file, position):
        mark = Library.bookmark(self.filter)
        if self.directory_key and mark and mark[0]:
            return self.directory_key, mark, file, position
        if self.directory_key and file and position > 0:
            # With no query, remember only the viewport. Keep the filter hidden.
            return self.directory_key, ("", 0, 0), file, position

    def navigate(self, generation, folder, file=None, *, keep_filter=False, position=0, refresh_row=None,
                 locations=None):
        if not self.can_navigate(generation):
            return False
        # Reload and preview/back keep the query. A project-root click never does.
        saved = None
        if keep_filter and self.preview_filter and (self.file or folder != self.folder):
            origin = self.preview_filter[0][0]
            if file or folder == origin[-1]:
                saved = self.preview_filter
        elif folder == self.folder:
            if (file or keep_filter) and self.directory_key and not self.file:
                saved = self.listing_bookmark(file, position)
                if not saved and keep_filter and not file and position > 0:
                    # A plain list has no preview path. Carry only the viewport, never an actionable row.
                    saved = self.directory_key, ("", 0, 0), None, position
            elif keep_filter:
                saved = self.preview_filter
        options = {}
        if saved:
            options["preview_filter"] = saved
            if refresh_row is not None:
                options["refresh_row"] = refresh_row
        if locations:
            options["locations"] = locations
        self.open(self.project, folder, file, **options)
        # Keep consecutive parent shortcuts in this pane after the focused row is removed.
        if self.reload:
            self.reload.grab_focus()
        return True

    def return_to_draft(self):
        w = self.window
        # Navigation flushes the composer. The file selection may still own
        # X11 PRIMARY, so use the range just committed with this operation.
        row = w.edit
        w.saved_selection = (row["operationID"], row["cursor"], row["anchor"])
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

    def up(self, generation, *, back=False):
        if not self.folder and not self.file:
            return False
        folder = self.folder if self.file else self.folder.rpartition("/")[0]
        if back and self.file and self.preview_filter and self.preview_filter[1][0]:
            # Back returns to the filtered source. Alt+Up opens the actual parent.
            origin = self.preview_filter[0][0]
            if origin[-1] != folder and origin[:-1] != self.filter_source()[:-1]:
                return False
            folder = origin[-1]
        return self.navigate(generation, folder, keep_filter=bool(self.file or self.preview_filter))

    def key(self, _event, key, _code, mods):
        ui = self.ui
        mods &= ui.gtk.accelerator_get_default_mod_mask()
        if self.batch and not self.preedit and self.batch.key(key, mods):
            return True
        if self.new_folder is not None and key in (ui.gdk.KEY_n, ui.gdk.KEY_N):
            required = ui.gdk.ModifierType.CONTROL_MASK | ui.gdk.ModifierType.SHIFT_MASK
            if mods != required or not self.can_navigate(self.generation) or (self.batch and self.batch.selecting):
                return False
            focus = self.window.win.get_focus()
            if (not focus or not focus.is_ancestor(self.page) or focus == self.filter
                    or focus.is_ancestor(self.filter) or not self.new_folder.is_sensitive()):
                return False
            self.new_folder.emit("clicked")
            return True
        if not parent_shortcut(ui.gdk, key, mods):
            return False
        focus = self.window.win.get_focus()
        return bool(focus and focus.is_ancestor(self.page) and self.up(self.generation))

    def activate(self, project, *, prepared_root=None):
        self.projects = self.permitted()
        self.owner = self.window.project, self.window.task
        if project in self.projects:
            self.open(project, prepared_root=prepared_root)
        else:
            self.choose()

    def invalidate(self):
        projects = self.permitted()
        if self.projects == projects:
            return
        previous, self.projects = self.projects, projects
        # Changes to other grants need fresh chooser rows, but must not
        # tear down an editor whose own grant and directory are unchanged.
        if ((self.file or self.filter is not None) and self.project in previous and self.project in projects
                and dict(previous[self.project], name=projects[self.project]["name"]) == projects[self.project]):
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
            self.preview_filter = None
            self.filter.set_visible(True)
            self.filter.grab_focus()

    def reset(self):
        self.directory_key = self.preview_filter = None
        self.preedit = False
        self.reload = self.root_link = self.new_folder = None
        self.attached = self.batch = self.filter = None
        self.generation += 1
        self.ui.clear(self.page)

    def leave(self):
        if self.batch and self.batch.selecting:
            self.batch.set_mode(False)
        if self.file:
            self.suspended = self.project, self.folder, self.file, self.preview_filter
            self.reset()
        else:
            self.preview_filter = None

    def resume(self):
        if self.suspended:
            pid, folder, file, saved = self.suspended
            if saved and saved[0][0][:-1] != self.filter_source()[:-1]:
                saved = None
            self.open(pid, folder, file, preview_filter=saved)

    def choose(self):
        self.suspended = self.file = None
        self.last_copy_locations = None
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
                self.return_to_draft()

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

        if self.fixed and (task or not office):
            self.keep_selection(preview)
        if office:
            if task:
                action(bar, tr("Append selection", "追加选文"), True)
            action(bar, tr("Quote Body", "引用正文"), False, True)
            return

        if can_quote():
            action(bar, tr("Quote selection", "引用选文"), True, True)
            action(bar, tr("Quote full text", "引用全文"), False, True)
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

    def read_folder(self, pid, folder, *, scoped):
        w = self.window
        try:
            snapshot = workspace_transfer.capture_folder(w.root, pid, folder)
        except (OSError, Reject, sqlite3.Error, ValueError):
            snapshot = None
        reply = w.call(action="compose", projectID=pid, mode="files", folder=folder)
        if snapshot and reply:
            reply["newFolder"] = snapshot
        if scoped:
            return attachments.listing(w.root, pid, folder, reply)
        if reply and any(not e["folder"] and workspace_reveal.supported(e["name"]) for e in reply["entries"]):
            # Only capture names and versions. Do not read a document until the user asks.
            try:
                return attachments.listing(w.root, pid, folder, reply)
            except (OSError, Reject, sqlite3.Error, ValueError):
                pass  # Preserve ordinary browsing when this optional snapshot is unavailable.
        return reply

    def open(self, pid, folder="", file=None, *, saved_copy=None, preview_filter=None,
             prepared_root=None, previous_view=None, refresh_row=None, checked_reload=None, locations=None):
        ui, w, tr = self.ui, self.window, self.ui.tr
        if pid not in self.permitted() or (self.fixed and pid != w.project):
            self.projects = self.permitted()
            self.choose()
            return
        # The editor opens its verified copy directly from the original preview.
        # Keep only the two relative locations, never reuse a receipt on reload.
        if (isinstance(saved_copy, local_reading.SavedCopy) and self.file
                and (pid, folder) == (self.project, self.folder)):
            locations = saved_copy.stamp[0], self.file, saved_copy.path
        self.reset()
        self.preview_filter = preview_filter
        opening = w.page, w.project, w.task, w.generation
        self.suspended, self.file = None, file
        self.project, self.folder = pid, folder
        source = self.filter_source()
        if self.last_copy_locations and self.last_copy_locations[0][:-1] != source[:-1]:
            self.last_copy_locations = None
        generation = self.generation
        row = ui.box(spacing=4)
        self.page.append(row)
        name = w.project_name(self.projects[pid])
        if not self.fixed:
            w.space_root(name)
        if folder or file:
            caption = tr("Back", "返回") if file else tr("Enclosing Folder", "上一级")
            up = ui.button(caption, lambda: self.up(generation, back=True), "go-previous" if file else "go-up", only=True)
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
        displayed_stamp = None
        visible_files = {}

        def refresh_view():
            # Explicit reload only. Do not let an old button replace a live editor or another task.
            if (not self.can_navigate(generation) or source != self.filter_source()
                    or w.copy_guard is not None or (self.batch and self.batch.selecting)):
                return False
            position = listing.get_vadjustment().get_value()
            if file and displayed_stamp is not None:
                self.open(pid, folder, file, preview_filter=self.preview_filter,
                          previous_view=(displayed_stamp, position), locations=locations)
                if self.reload:
                    self.reload.grab_focus()
                return True
            # An external editor can add a sibling before the visible row.
            # Carry coordinates only, never the old widget or an actionable selection.
            anchor = None
            if not file and visible_files and position > 0:
                bottom = position + listing.get_vadjustment().get_page_size()
                for key, entry in visible_files.items():
                    if not entry.get_mapped():
                        continue
                    point = entry.translate_coordinates(content, 0, 0)
                    if point and point[1] < bottom and point[1] + entry.get_height() > position:
                        anchor = key, position - point[1]
                        break
            return self.navigate(generation, folder, file, keep_filter=True, position=position,
                                 refresh_row=anchor, locations=locations)

        self.reload = ui.button(tr("Reload", "重新加载"), refresh_view, "view-refresh", only=True)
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
            self.keep_selection(self.filter)

            def composing(_entry, value):
                if generation == self.generation:
                    self.preedit = bool(value)

            def stop(search):
                if search is self.filter and generation == self.generation:
                    self.preview_filter = None
                    search.set_text("")
                    search.hide()
                    self.reload.grab_focus()

            self.filter.connect("stop-search", stop)
            self.filter.get_delegate().connect("preedit-changed", composing)
        content = ui.box(True, 4)
        listing = ui.scroll(content)
        self.page.append(listing)
        if self.fixed and not file and self.owner == (pid, w.task):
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

        file_owner = reading_panel.preview_owner(self, pid)

        def same_file():
            return (current() and not w.temp and file_owner == reading_panel.preview_owner(self, pid)
                    and self.file == file and self.folder == folder and self.project == pid)

        if file and local_reading.picture_type(file):
            listing.hide()
            self.picture(pid, file, status, same_file)
            return

        scoped = self.owner == (pid, w.task) and attachments.allowed(w, pid)
        locate_button = None
        destination = None

        def offer_folder(saved):
            nonlocal locate_button, destination
            destination = saved
            if locate_button is not None:
                return

            def locate():
                if (not self.can_navigate(generation) or not same_file() or source != self.filter_source()
                        or w.busy or w.composing or w.copy_guard or (self.batch and self.batch.selecting)):
                    return
                # Back keeps the original filter. This explicit action starts a fresh, unfiltered list.
                origin, pair = destination
                self.open(pid, origin[-1], locations=pair)
                if self.reload:
                    self.reload.grab_focus()

            locate_button = ui.button(tr("Locate original and copy", "定位原件和副本"), locate, "folder")
            self.page.append(locate_button)

        def offer_locations(directory, original, target):
            nonlocal locations
            if (not same_file() or source != self.filter_source() or original == target
                    or any(p.rpartition("/")[0] != folder for p in (original, target))):
                return
            locations = directory, original, target
            if self.fixed and w.task and source[3]:
                # A closed inspector can be reopened in the same run. Store no
                # content or authority, and resolve the directory again on click.
                self.last_copy_locations = source, locations
            offer_folder((source, locations))

        def show(reply):
            nonlocal displayed_stamp
            pdf = bool(file and PurePosixPath(file).suffix.lower() == ".pdf")
            if not current() or ((previous_view is not None or pdf or saved_copy is not None or locations) and
                                 (not same_file() or source != self.filter_source())):
                return
            if not reply:
                if pdf:
                    # The reader reports no reason here. A suffix alone cannot confirm the format.
                    hint = tr("No preview. Go back and check the file and your access.",
                              "无法预览。请返回列表，核对文件和访问权限。")
                    if workspace_reveal.supported(file):
                        hint += tr(" If available, try Open With next to the file name (up to 16 MiB).",
                                   "如文件名旁有“打开方式”，可尝试选择应用（文件上限 16 MiB）。")
                    status.set_text(hint)
                    return
                status.set_text(
                    tr(
                        "Cannot open. Check access and format (text 128 KiB, Office 16 MiB).",
                        "无法预览，请检查权限和格式（文本 128 KiB，Office 16 MiB）。",
                    )
                    if file
                    else tr("Folder unavailable", "无法打开文件夹")
                )
                return
            if saved_copy is not None:
                # A receipt identifies the published version, not the next occupant of its path.
                if (not isinstance(saved_copy, local_reading.SavedCopy)
                        or opening != (w.page, w.project, w.task, w.generation)):
                    return
                if (saved_copy.project, saved_copy.path, saved_copy.stamp) != (pid, file, reply["stamp"]):
                    status.set_text(tr("The saved copy changed. Reload to review the current file.",
                                       "另存的副本已变更。请重新加载以查看当前文件。"))
                    return
            if file and locations and (locations[0] != reply["stamp"][0] or file not in locations[1:]):
                status.set_text(tr("Cannot verify the original folder. Check access and reload.",
                                   "无法核实原文件夹，请检查权限后重新加载。"))
                return
            status.set_text("")
            if file:
                value = reply["content"]

                view = reply["view"]
                # A small PDF can pass the UTF-8 text reader. Never display its object stream.
                if pdf:
                    try:
                        workspace_reveal._format(file, reply["data"])
                    except Reject:
                        status.set_text(tr("Cannot preview this file. Check the PDF format.",
                                           "无法预览，请检查 PDF 格式。"))
                        return
                    hint = tr("PDF preview is unavailable here.", "这里无法预览 PDF。")
                    if workspace_reveal.supported(file):
                        hint += tr(" Go back and choose Open With on the file row if available.",
                                   "请返回文件列表，如有“打开方式”，可点选查看。")
                    content.append(ui.label(hint, "small", True))
                elif view["notice"]:
                    content.append(ui.label(view["notice"].split(" / ")[-1 if ui.zh else 0], "small", True))
                if not pdf and not view["truncated"] and any(f["editable"] for f in view["fields"]):
                    def edit_copy():
                        if not w.busy and not w.copy_guard:
                            reading_panel.copy_editor(self, pid, file, reply, current)

                    content.append(ui.button(tr("Edit a copy", "编辑副本"), edit_copy, "document-save-as"))
                owner = w.project, w.task, w.generation
                if locations:
                    offer_locations(*locations)

                def same_preview():
                    return same_file() and owner == (w.project, w.task, w.generation)

                if saved_copy and workspace_reveal.matches(saved_copy, pid, file, reply["stamp"]):
                    content.prepend(workspace_reveal.open_with(
                        w, ui, self.projects[pid], saved_copy, status, same_preview))
                elif (not saved_copy and opening == (w.page, *owner)
                      and workspace_reveal.preview_supported(file, view.get("kind"))):
                    # Reopening a refreshed preview is a new explicit choice, not a saved-copy receipt.
                    def current_document():
                        return (same_preview() and source == self.filter_source()
                                and not w.composing and w.copy_guard is None)

                    content.prepend(workspace_reveal.open_with(
                        w, ui, self.projects[pid], None, status, current_document,
                        path=file, preview_stamp=reply["stamp"], on_copy=offer_locations))

                def duplicate():
                    if not same_file() or not copy.get_sensitive() or not w.inspector.allowed():
                        return
                    copy.set_sensitive(False)
                    status.set_text(tr("Copying…", "正在复制…"))

                    def finish(target):
                        if not same_file():
                            return
                        if target:
                            self.open(pid, folder, target, preview_filter=self.preview_filter,
                                      locations=(reply["stamp"][0], file, target))
                        else:
                            status.set_text(tr("Copy not confirmed. Reload the folder.",
                                               "未确认复制结果，请刷新目录。"))

                    suffix = tr("copy", "副本")
                    w.async_call(lambda: local_reading.duplicate_document(
                        w.root, pid, file, reply, suffix, same_file), finish)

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
                if not pdf:
                    preview = ui.label(value or tr("Empty file", "空文件"), "answer", True, selectable=True)
                    content.append(preview)
                    self.insert_actions(pid, file, reply, preview, status, current)
                displayed_stamp = reply["stamp"]
                if previous_view is not None:
                    original, offset = previous_view
                    if original != displayed_stamp:
                        status.set_text(tr("The file changed. Check the current file before opening it.",
                                           "文件已变更，请先核对当前文件再打开。") if pdf else
                                        tr("The file changed. Review the new preview.",
                                           "文件已变更，请重新核对预览。"))
                    elif offset > 0 and w.win.get_focus() == self.reload:
                        def active_preview():
                            return (same_file() and source == self.filter_source()
                                    and w.win.get_focus() == self.reload and self.can_navigate(generation))

                        ui.history_panel.ScrollRestore(ui, listing).schedule(listing, active_preview, offset)
                if value and not pdf:
                    row.append(
                        ui.button(
                            tr("Copy", "复制"), lambda: w.win.get_clipboard().set(value), "edit-copy", only=True
                        )
                    )
                if scoped and reply.get("attachment") and opening == (w.page, *owner):
                    draft_attachment.file_action(self, row, status, pid, file, reply, same_preview)
                return
            roles = {}
            if (not folder and not locations and self.last_copy_locations and same_file()
                    and source == self.filter_source() and self.last_copy_locations[0][:-1] == source[:-1]):
                offer_folder(self.last_copy_locations)
            if locations:
                directory, original, target = locations
                index = reply.get("selection")
                before = reply.get("newFolder")
                if (not self.can_navigate(generation) or not index or index[:3] != (pid, folder, directory)
                        or (before and (before[:2] != (pid, folder) or before[2][:2] != directory))):
                    status.set_text(tr("Cannot verify the original folder. Check access and reload.",
                                       "无法核实原文件夹，请检查权限后重新加载。"))
                    return
                for path, title in ((original, tr("Original location", "原件位置")),
                                    (target, tr("Copy location", "副本位置"))):
                    if path in index[3]:
                        roles[PurePosixPath(path).name] = title
            if locations and len(roles) != 2:
                status.set_text(tr("Could not locate both files in this list. Check the folder and access.",
                                   "当前列表未找到两份文件，请核对文件夹和权限。"))
            elif reply["limited"]:
                status.set_text(tr("Showing a limited list", "仅显示部分文件"))
            elif not reply["entries"]:
                status.set_text(tr("No accessible files", "暂无可访问文件"))
            batch = None
            actions = []
            if (self.fixed and w.task and self.owner == (pid, w.task) and not w.temp
                    and opening == (w.page, w.project, w.task, w.generation)
                    and (w.state or {}).get("platform") == "linux"):
                captured = reply.get("newFolder")
                if captured and captured[:2] == (pid, folder):
                    def terminal_current():
                        return (current() and w.page == "task" and w.inspector_open and not self.preedit
                                and not w.composing and not self.file and self.owner == (pid, w.task)
                                and source == self.filter_source() and not (batch and batch.selecting))

                    terminal = ui.box(True, 10)
                    feedback = ui.label("", "small", True, visible=False)
                    terminal.append(workspace_reveal.terminal_button(
                        w, ui, self.projects[pid], feedback, directory=captured, current=terminal_current))
                    terminal.append(feedback)
                    self.page.append(terminal)
                    actions.append(terminal)
                else:
                    self.page.append(ui.label(tr("Terminal unavailable. Reload to verify this folder.",
                                                 "终端不可用，请刷新后核对目录。"), "small", True))
            if scoped and attachments.allowed(w, pid) and reply.get("selection") and reply["selection"][3]:
                def live():
                    return (current() and self.owner == (pid, w.task) and w.inspector.allowed()
                            and (w.page == "task" and w.inspector_open if self.fixed else w.page == "files"))

                def done():
                    if self.fixed:
                        w.close_inspector()
                        w.render()
                        self.focus_draft()
                    else:
                        self.return_to_draft()

                self.batch = batch = attachments.Selection(w, ui, reply["selection"], status, live, done)
                self.page.insert_child_after(batch.bar, listing)
            if reply.get("newFolder"):
                def create():
                    if current():
                        saved = self.listing_bookmark(None, adjustment.get_value())
                        transfer_panel.new_folder(self, reply["newFolder"], saved)

                title = tr("New Folder", "新建文件夹")
                self.new_folder = button = ui.button(title, create, "folder-new", only=True)
                button.set_tooltip_text(title + "  Ctrl+Shift+N")
                row.insert_child_after(button, self.reload.get_prev_sibling())
            entries = []
            adjustment = listing.get_vadjustment()
            index = reply.get("selection")
            before = reply.get("newFolder")
            if index and before and before[2][:2] != index[2]:
                index = None

            def live_listing():
                return (current() and not w.temp and not self.preedit and not w.composing and not self.file
                        and not (batch and batch.selecting) and source == self.filter_source()
                        and (w.page == "task" and w.inspector_open and w.project == pid
                             and self.owner == (pid, w.task) if self.fixed else w.page == "files"))

            rows = reply["entries"]
            if locations:
                order = {name: i for i, name in enumerate(roles)}
                # Do not turn an unavailable exact path into a normal clickable row.
                names = {PurePosixPath(p).name for p in locations[1:]}
                rows = sorted((item for item in rows if item["name"] not in names
                               or (not item["folder"] and item["name"] in roles)),
                              key=lambda item: order.get(item["name"], len(order)))

            def open_row(path):
                pair = locations if locations and path in locations[1:] else None
                if pair and (not live_listing() or w.copy_guard or w.busy):
                    return False
                return self.navigate(generation, folder, path, position=adjustment.get_value(), locations=pair)

            for item in rows:
                path = str(PurePosixPath(folder) / item["name"])
                go = (
                    (lambda p=path: self.navigate(generation, p))
                    if item["folder"]
                    else (lambda p=path: open_row(p))
                )
                name = item["name"]
                if not item["folder"] and name in roles:
                    name = roles[name] + " · " + name
                if batch and not item["folder"]:
                    entry = batch.row(path, name, go)
                else:
                    entry = ui.button(name, go, "folder" if item["folder"] else "text-x-generic")
                entries.append((item["name"].casefold(), entry))
                if not item["folder"] and index and index[:2] == (pid, folder) and path in index[3]:
                    visible_files[(path, *index[3][path][:2])] = entry
                if not item["folder"] and index and path in index[3] and workspace_reveal.supported(path):
                    action = workspace_reveal.open_with(
                        w, ui, self.projects[pid], None, status, live_listing, path=path, listing=index,
                        on_copy=offer_locations)
                    actions.append(action)
                    # Keep the original filter target and attachment gesture subtree intact.
                    line = ui.box(spacing=4)
                    entry.set_hexpand(True)
                    entry.bind_property("visible", line, "visible", 0)
                    line.append(entry)
                    line.append(action)
                    content.append(line)
                else:
                    content.append(entry)

            if batch and (self.new_folder or actions or locate_button):
                def toggle(selecting, new_folder=self.new_folder):
                    if locate_button:
                        locate_button.set_visible(not selecting)
                    if new_folder:
                        new_folder.set_sensitive(not selecting)
                    for action in actions:
                        action.set_visible(not selecting)

                batch.toggle = toggle

            def filter_rows(search):
                key = search.get_text().strip().casefold()
                for name, entry in entries:
                    entry.set_visible(key in name)
                if batch:
                    batch.filtered()
                empty.set_visible(bool(key and entries) and not any(key in name for name, _ in entries))

            empty = ui.label(tr("No matching files", "没有匹配的文件"), "small", visible=False)
            content.append(empty)
            self.filter.connect("changed", filter_rows)
            filter_rows(self.filter)

            # Reuse the directory identity from this fresh authorized listing.
            # Never resurrect batch checks or a widget captured by the old page.
            snapshot = reply.get("selection") or reply.get("newFolder")
            if snapshot and snapshot[:2] == (pid, folder):
                self.directory_key = source, snapshot[2][:2]
            # A just-created child starts unfiltered. Keep the parent bookmark
            # for Up, then verify it against the fresh parent listing below.
            if self.preview_filter and self.preview_filter[0][0][-1] != folder:
                return
            saved, self.preview_filter = self.preview_filter, None
            if (saved and saved[0] == self.directory_key and self.can_navigate(generation)
                    and source == self.filter_source()
                    and not self.filter.get_visible() and not self.filter.get_text()):
                _, mark, path, position = saved
                if mark[0]:
                    self.filter.set_text(mark[0])
                    self.filter.set_visible(True)
                    if locations:
                        offer_locations(*locations)
                if w.win.get_focus() == self.reload:
                    if mark[0]:
                        Library.focus_filter(self.filter, mark)
                    if position and (path is None or any(
                        not item["folder"] and item["name"] == PurePosixPath(path).name for item in reply["entries"]
                    )):
                        # Restore only the viewport, never a selection or a file operation.
                        focus = w.win.get_focus()

                        def active():
                            return (self.can_navigate(generation) and source == self.filter_source()
                                    and w.win.get_focus() == focus and self.filter.get_visible() == bool(mark[0])
                                    and self.filter.get_text() == mark[0])

                        restore = ui.history_panel.ScrollRestore(ui, listing)
                        self.filter.connect("changed", restore.cancel)

                        def offset():
                            if refresh_row is not None and path is None:
                                key, delta = refresh_row
                                entry = visible_files.get(key)
                                if entry is not None and entry.get_mapped():
                                    point = entry.translate_coordinates(content, 0, 0)
                                    if point:
                                        return point[1] + delta
                            return position

                        restore.schedule(listing, active, offset)

        if file:
            if checked_reload is not None:
                # The editor already reopened the reviewed version. Do not start a second read
                # after dismissing the user's draft, or promote it to a saved-copy receipt.
                show(checked_reload)
            else:
                w.async_call(lambda: local_reading.read_document(w.root, pid, file, current), show)
            return
        if prepared_root is not None:
            show(prepared_root)
        else:
            # Locating plain text also needs the checked row identities. Attachment
            # actions above remain conditional on the actual composer permissions.
            w.async_call(lambda: self.read_folder(pid, folder, scoped=scoped or bool(locations)), show)


class Library:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        self.popup = None

    def dismiss(self):
        if self.popup is None:
            return False
        self.popup.popdown()
        return True

    def hold_rows(self, state):
        # Keep the anchor during token delivery, never across a new run,
        # metadata edit, change of permissions or change of available actions.
        old = self.w.state
        if not self.popup or not old or old["projects"] != state["projects"]:
            return False

        def rows(snapshot):
            for task in snapshot["tasks"]:
                yield dict(task, version=None) if task["canStop"] else task

        return (dict(old, tasks=None) == dict(state, tasks=None)
                and list(rows(old)) == list(rows(state)))

    def space(self, project=None):
        if not self.w.busy and self.w.flush():
            self.w.open_space(project)

    def menu(self, anchor, *, project=None, task=None):
        w, ui, tr = self.w, self.ui, self.ui.tr
        if self.popup or not anchor.get_mapped() or not anchor.is_sensitive():
            return
        if (task and w.center and w.selection.editing) or w.busy:
            return
        center_row = task and w.center and anchor.is_ancestor(w.overview)
        if not (w.selection.save_draft() if center_row else w.flush()):
            return

        def current_project():
            return not project or any(
                all(row.get(k) == project.get(k) for k in ("id", "name", "folder", "files"))
                for row in (w.state or {}).get("projects", [])
            )

        if not current_project():
            return
        title = w.project_name(project) if project else task["title"]
        generation = w.generation
        origin = w.page, w.project, w.task
        focus = w.win.get_focus() or anchor
        popup = self.popup = ui.gtk.Popover()
        popup.set_parent(anchor)
        if anchor.is_ancestor(w.nav):
            popup.set_position(ui.gtk.PositionType.RIGHT)
        if not popup.get_display().is_composited():
            popup.set_has_arrow(False)
            popup.add_css_class("running-flat")
        options = ui.box(True, 2, width_request=234)
        popup.set_child(options)
        dialog = col = entry = notice = None

        def same_view():
            return not w.closed and generation == w.generation and origin == (w.page, w.project, w.task)

        def close(*_):
            if self.popup is popup:
                self.popup = None
            anchor.disconnect(unmap)
            popup.unparent()
            if same_view() and focus.get_mapped() and focus.is_sensitive():
                focus.grab_focus()

        unmap = anchor.connect("unmap", lambda *_: popup.popdown())
        popup.connect("closed", close)

        def leave(fn):
            if self.popup is not popup or not popup.get_visible():
                return
            popup.popdown()
            if same_view() and current_project() and not w.busy:
                fn()

        def apply(change, value=None):
            nonlocal generation
            # Never commit a stale task action behind this window's file editor.
            if task and w.copy_guard:
                if dialog:
                    dialog.close()
                return
            if (dialog and not dialog.get_visible()) or w.busy or not same_view():
                return
            if center_row and (change == "restore" or change == "archive" and w.selection.enabled):
                w.selection.organize_one(task)
                return
            if not w.flush():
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
            # Only removing or restoring the active thread can retire the
            # editor. A title, pin or another row must leave its panes usable.
            if (task and change in ("archive", "restore", "delete") and w.task
                    and (not w.snapshot or w.snapshot["thread"] == task["thread"])):
                w.generation += 1
                generation = w.generation
            if dialog:
                dialog.set_focus(None)
                col.set_sensitive(False)

            def finish(reply):
                w.busy = False
                if not reply:
                    if not dialog or dialog.get_visible():
                        content = col if dialog else w.modal(" ".join(title.split()), height=160, width=440)[1]
                        content.set_sensitive(True)
                        message = tr("Could not save. Check the name and task status.",
                                     "未保存，请核对名称与任务状态。")
                        if notice is None:
                            content.append(ui.label(message, "small", True))
                        else:
                            notice.set_text(message)
                            notice.set_visible(True)
                            if same_view():
                                entry.grab_focus_without_selecting()
                else:
                    if dialog:
                        dialog.close()
                    if (
                        task
                        and change in ("delete", "archive")
                        and w.snapshot
                        and w.snapshot["thread"] == task["thread"]
                    ):
                        w.edit = None
                        w.select(task["projectID"])
                w.refresh(invalidate=True)

            if not current_project():
                finish(None)
                return
            w.async_call(lambda: w.call(action="compose", **req), finish)

        def rename():
            nonlocal dialog, col, entry, notice
            # Let the wrapped notice contribute to the minimum size, keeping Save in view.
            panel = ui.margins(ui.box(True, 10), 18)
            dialog, col = w.modal(" ".join(title.split()), panel=panel, height=210, width=440)
            # Entry limits characters. Keep the pasted text intact for the owner's byte check.
            entry = ui.gtk.Entry(text=project["name"] if project else title)
            entry.update_property([ui.gtk.AccessibleProperty.LABEL], [tr("Name", "名称")])
            col.append(entry)
            notice = ui.label("", "small", True, visible=False)
            col.append(notice)

            def validate(*_):
                value = entry.get_text()
                error = ""
                try:
                    library.name(value)
                except Reject as exc:
                    if str(exc) == "tooLarge":
                        error = tr("Shorten the name to 256 bytes or less.", "请将名称缩短至 256 字节以内。")
                    elif not value.strip():
                        error = tr("Enter a name.", "请输入名称。")
                    else:
                        error = tr("Remove hidden characters from the name.", "请移除名称中的不可见字符。")
                else:
                    if project and ("/" in value or "\\" in value):
                        error = tr("Project names cannot contain / or \\.", "项目名称不能包含 / 或 \\。")
                notice.set_text(error)
                notice.set_visible(bool(error))
                save.set_sensitive(not error)
                return not error

            def submit(*_):
                if col.get_sensitive() and validate():
                    apply("rename", entry.get_text())

            save = ui.button(tr("Save", "保存"), submit, style="primary")
            col.append(save)
            entry.connect("changed", validate)
            entry.connect("activate", submit)
            validate()
            entry.grab_focus()
            entry.select_region(0, -1)

        def confirm():
            nonlocal dialog, col
            dialog, col = w.modal(" ".join(title.split()), height=250, width=440)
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

        running = bool(task and (task["canStop"] or task.get("stopping")))

        def action(name, fn, icon, enabled=True):
            item = ui.button(name, lambda: leave(fn) if enabled else None, icon)
            item.set_sensitive(enabled)
            options.append(item)

        if project:
            pid = project["id"]
            action(tr("Project tasks", "项目任务"), lambda: w.show_center(pid), "view-list")
            if project["files"]:
                action(tr("Browse files", "浏览文件"), lambda: self.space(pid), "folder")
                status = ui.label("", "small", True, visible=False)
                options.append(workspace_reveal.button(w, ui, project, status, dismiss=popup.popdown))
                options.append(status)
                if not w.temp and (w.state or {}).get("platform") == "linux":
                    feedback = ui.label("", "small", True, visible=False)
                    options.append(workspace_reveal.terminal_button(
                        w, ui, project, feedback, dismiss=popup.popdown,
                        current=lambda: self.popup is popup and same_view() and current_project()))
                    options.append(feedback)
            action(tr("New task", "新建任务"), lambda: w.recovery.new(pid), "list-add")
            options.append(ui.gtk.Separator())
        else:
            if task["canStop"]:
                action(tr("Stop", "停止"), lambda: self.stop(task), "media-playback-stop")
            pin = task["pinned"]
            action(tr("Unpin", "取消置顶") if pin else tr("Pin", "置顶"),
                   lambda: apply("unpin" if pin else "pin"), "view-pin", not running)
        action(tr("Rename", "重命名"), rename, "document-edit", not running)
        if task:
            if move_panel.available(w, task):
                action(tr("Move to Workspace…", "移到工作区…"),
                       lambda: move_panel.present(w, ui, task), "folder", not running)
            if reading_panel.allowed(w, task["projectID"]):
                action(tr("Export conversation", "导出会话"),
                       lambda: reading_panel.save_thread(w, ui, task), "document-save-as")
            if task["canRemove"] or (task["archived"] and not w.center):
                archived = task["archived"]
                action(tr("Restore", "恢复") if archived else tr("Archive", "归档"),
                       lambda: apply("restore" if archived else "archive"), "folder", not running)
            if task["canRemove"]:
                action(tr("Delete", "删除"), confirm, "edit-delete", not running)

        popup.popup()

    def stop(self, task):
        w = self.w
        if task.get("goalState"):
            w.goals.stop_from_row(task)
            return

        def cancel():
            # A retry reuses the task ID. Never adopt a newer run or the visible editor.
            detail = w.call(action="compose", mode="read", task=task["id"], projectID=task["projectID"])
            if detail["canStop"] and not detail.get("goal") and local_reading.same_head(task, detail):
                return w.stop_request(detail)

        w.async_call(cancel, lambda _: w.refresh())

    @staticmethod
    def bookmark(entry):
        if entry and entry.get_visible():
            field = entry.get_delegate()
            anchor = field.get_property("selection-bound")
            return field.get_text(), anchor, field.get_position()

    @staticmethod
    def focus_filter(entry, mark):
        if entry and mark and entry.get_visible() and entry.get_text() == mark[0]:
            entry.grab_focus()
            entry.get_delegate().select_region(mark[1], mark[2])

    def search_return(self):
        w = self.w
        page, scope, mark = w.search_back
        if not w.busy and not w.composing and w.flush():
            if page == "center":
                w.navigate(page)
                if w.center and w.center_scope == scope:
                    self.focus_filter(w.center_find, mark)
                return
            files = w.space_files
            owner = w.project, w.task
            reload = files.owner != owner and not files.suspended
            files.owner = owner
            w.navigate("files")
            if w.page != "files" or scope != files.project or scope not in files.permitted():
                return
            if reload:
                files.open(scope, files.folder)
                if mark and files.filter:
                    files.filter.set_visible(True)
                    files.filter.set_text(mark[0])
            self.focus_filter(files.filter, mark)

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
        if w.closed or w.busy or w.composing or (w.center and w.selection.editing):
            return
        if getattr(self, "lookup_entry", None):
            self.lookup_entry.grab_focus()
            return
        from threading import Event

        def scopes():
            state = w.state or {}
            names = {p["id"]: w.project_name(p) for p in state.get("projects", [])}
            if w.scope_available(state, None):
                names[None] = tr("No project", "无项目")
            return names

        projects = scopes()
        scope = local_reading.search_scope((w.state or {}).get("projects", ()), projects)
        captions = []
        route = None
        if w.center:
            route = ("center", w.center_scope, self.bookmark(w.center_find))
        elif w.page == "files":
            if w.space_files.preedit:
                return
            route = ("files", w.space_files.project, self.bookmark(w.space_files.filter))
        origin = w.page, w.project, w.task, w.generation
        focus = w.win.get_focus()
        title = tr("Search tasks", "搜索任务")
        panel = ui.margins(ui.box(True, 12), 16)
        dialog, _ = w.modal(title, width=610, height=490, panel=panel)
        bar = ui.box(spacing=8)
        entry = self.lookup_entry = ui.gtk.SearchEntry(
            placeholder_text=tr("Titles and messages", "标题和消息"), hexpand=True
        )
        bar.append(entry)
        bar.append(ui.button(tr("Done", "完成"), dialog.close))
        panel.append(bar)
        hits = ui.box(True, 5)
        panel.append(ui.scroll(hits))
        note = ui.label("", "small", True)
        panel.append(note)
        token, opening, chosen, activate = Event(), False, False, None

        def current():
            nonlocal projects
            if w.closed or origin != (w.page, w.project, w.task, w.generation):
                return False
            names = scopes()
            if local_reading.search_scope((w.state or {}).get("projects", ()), names) != scope:
                return False
            if names != projects:
                # Global hits depend on messages and titles only. Leave the
                # entry, focus and loaded pages intact, including same-name roots.
                projects = names
                for pid, title, detail, header, button in captions:
                    caption = projects[pid] + " · " + title
                    header.set_text(caption)
                    button.set_tooltip_text(caption + detail)
                    button.update_property([ui.gtk.AccessibleProperty.LABEL], [caption + detail])
            return True

        def finish(*_):
            token.set()
            captions.clear()
            self.lookup_entry = None
            if not chosen and current():
                if route and route[2]:
                    self.focus_filter(w.center_find if w.center else w.space_files.filter, route[2])
                elif focus and focus.get_mapped() and focus.get_sensitive():
                    focus.grab_focus()
                elif w.page == "task" and w.input.get_mapped():
                    w.input.grab_focus()

        def reset(*_):
            nonlocal token, opening, activate
            token.set()
            token, opening, activate = Event(), False, None
            captions.clear()
            ui.clear(hits)
            note.set_text("")

        def lookup(cursor=None):
            nonlocal activate
            query = entry.get_text().strip()
            if not query or not current() or not dialog.get_visible():
                return
            if len(query) > 256:
                note.set_text(tr("Use up to 256 characters.", "请输入不超过 256 个字符。"))
                return
            guard = token
            note.set_text(tr("Searching…", "正在查找…"))

            def valid():
                return not guard.is_set() and current() and dialog.get_visible() and token is guard

            def open_row(item):
                nonlocal opening
                if not valid() or opening or w.busy or w.composing:
                    return
                opening = True

                def checked(ok):
                    nonlocal chosen, opening
                    if not valid():
                        return
                    opening = False
                    if not ok:
                        reset()
                        note.set_text(tr("Task changed or unavailable.", "任务已变更或不可用。"))
                        return
                    if w.busy or w.composing or not w.flush():
                        return
                    chosen = True
                    dialog.close()
                    pid, task = item["projectID"], item["id"]
                    if (w.page, w.project, w.task) != ("task", pid, task):
                        w.select(pid, task, history=True)
                    if (w.page, w.project, w.task) != ("task", pid, task):
                        return
                    if route:
                        w.search_back = route
                        w.header()
                    if item.get("match"):
                        if w.reader.current() and local_reading.same_head(item, w.snapshot):
                            w.reader.show(query, item["match"], center=item)
                        else:
                            w.center_pending = (item, query)
                            w.locate_center_hit()
                    elif w.reader.origin:
                        w.reader.close()

                w.async_call(lambda: local_reading.center_current(w.root, item), checked)

            def show(reply):
                nonlocal activate
                if not valid():
                    return
                if not reply:
                    reset()
                    note.set_text(tr("Search unavailable", "无法搜索"))
                    return
                note.set_text(tr("Some tasks unavailable.", "部分任务暂不可用。") if reply["skipped"] else "")
                for item in reply["hits"]:
                    pid = item["projectID"]
                    title = " ".join(item["title"].split()) or tr("Untitled", "未命名")
                    header = ui.label(projects[pid] + " · " + title)
                    detail = ""
                    role = item.get("searchField")
                    line = ui.box(True, 4)
                    line.append(header)
                    if role:
                        excerpt = (tr("You", "你") if role == "prompt" else "Floe") + " · " + item["excerpt"]
                        line.append(ui.label(excerpt, "small"))
                        detail = " · " + excerpt
                    go = lambda hit=item: open_row(hit)
                    if activate is None:
                        activate = go
                    button = ui.button(projects[pid] + " · " + title + detail, go)
                    captions.append((pid, title, detail, header, button))
                    button.set_child(line)
                    hits.append(button)
                if reply["following"]:
                    def more():
                        if valid() and load.get_parent() == hits and not opening:
                            hits.remove(load)
                            lookup(reply["following"])

                    load = ui.button(tr("Load more", "加载更多"), more, "go-down")
                    hits.append(load)
                elif not hits.get_first_child() and not reply["skipped"]:
                    note.set_text(tr("No matching tasks", "没有匹配的任务"))

            w.async_call(
                lambda: local_reading.task_search(w.root, projects, query, cursor, lambda: not guard.is_set()),
                show,
            )

        def first_hit(_controller, key, *_):
            if key == ui.gdk.KEY_Down and activate:
                hits.get_first_child().grab_focus()
                return True
            return False

        keys = ui.gtk.EventControllerKey()
        keys.connect("key-pressed", first_hit)
        entry.add_controller(keys)
        dialog.connect("unrealize", finish)
        reading_panel.watch(w, ui, dialog, current)
        entry.connect("stop-search", lambda *_: dialog.close())
        entry.connect("changed", reset)
        entry.connect("search-changed", lambda *_: lookup())
        entry.connect("activate", lambda *_: activate() if activate else None)
        entry.grab_focus()
