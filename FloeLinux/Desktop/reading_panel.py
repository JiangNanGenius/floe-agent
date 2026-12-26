# SPDX-License-Identifier: MPL-2.0
"""GTK clients of the local, grant-checked reading operations."""

from pathlib import PurePosixPath
from threading import Event

import local_reading as local
import message_menu
import task_inspector


def watch(w, ui, dialog, current):
    closed = Event()
    dialog.connect("unrealize", lambda *_: closed.set())

    def check():
        if closed.is_set():
            return False
        if w.closed or not current():
            closed.set()
            dialog.close()
            return False
        return True

    ui.glib.timeout_add(120, check)
    return lambda: not closed.is_set() and not w.closed and current()


def received_action(w, ui):
    """The socket may carry only a prefix. Read the persisted turn on demand."""
    detail = w.snapshot
    if (not detail or not detail.get("notice") or not detail.get("answer")
            or detail["status"] not in ("completed", "failed", "interrupted", "cancelled")
            or not w.feed.get_visible() or not w.body.get_visible()):
        return None
    owner = task_inspector.owner(w)
    if not owner:
        return None

    def current():
        return (owner == task_inspector.owner(w) and w.snapshot == detail
                and w.feed.get_visible() and w.body.get_visible())

    def read():
        store = local.Store(w.root)
        with store.tx() as db:
            row = task_inspector.current(store, db, owner)
            local.check("webOrigin" not in row and row["phase"] == detail["status"]
                        and row["output"].startswith(detail["answer"]), "conflict")
            version, text = row["version"], row["output"]
        if local.visible(text):
            return version, text

    def valid(version):
        try:
            store = local.Store(w.root)
            with store.tx(timeout=0.025) as db:
                return task_inspector.current(store, db, owner)["version"] == version
        except task_inspector.ERRORS:
            return False

    def show():
        if not current() or not w.inspector.allowed():
            return
        tr = ui.tr
        layout = ui.margins(ui.box(True, 10), 16)
        dialog, _ = w.modal(tr("Received reply", "已收到的回复"), panel=layout, width=590, height=520)
        active = watch(w, ui, dialog, current)
        note = ui.label(tr("Loading…", "正在读取…"), "small", True)
        layout.append(note)

        def finish(result):
            if not active():
                return
            if not result or not valid(result[0]):
                note.set_text(tr("Reply unavailable. Reopen the conversation.", "无法读取回复，请重新打开会话。"))
                return
            version, text = result
            note.set_text(tr(*task_inspector.STATES[detail["status"]]))
            view = ui.gtk.TextView(editable=False, cursor_visible=False, wrap_mode=ui.gtk.WrapMode.WORD_CHAR)
            view.get_buffer().set_text(text)
            layout.append(ui.scroll(view))

            def copy():
                if active() and valid(version):
                    w.win.get_clipboard().set(text)
                else:
                    dialog.close()

            layout.append(ui.button(tr("Copy full text", "复制全文"), copy, "edit-copy"))

        w.async_call(read, finish)

    return show


def open_copy(browser, project, target):
    # Both copy actions stay in this folder. Back rechecks the original directory and owner.
    if isinstance(target, local.OfficeCopy):
        browser.open(project, browser.folder, target.path, saved_copy=target, preview_filter=browser.preview_filter)
    else:
        browser.open(project, browser.folder, target, preview_filter=browser.preview_filter)


def preview_owner(browser, project):
    # Space can show B while the hidden conversation loses access to A.
    # Only the independent file pane owns that preview and its editor.
    w = browser.window
    separate = (w.page == "files" and not browser.fixed and browser.project == project
                and w.project is not None and w.project != project)
    return w.page, w.project, w.task, browser.generation if separate else w.generation


def copy_editor(browser, project, path, snapshot, current):
    ui, w = browser.ui, browser.window
    gtk, tr = ui.gtk, ui.tr
    source = PurePosixPath(path)
    fields = [f for f in snapshot["view"]["fields"] if f["editable"]]

    origin = preview_owner(browser, project)
    if not fields or not current():
        return
    layout = ui.margins(ui.box(True, 10), 18)
    dialog, _ = w.modal(tr("Edit a copy", "编辑副本"), panel=layout, width=530, height=470)
    active = watch(w, ui, dialog, lambda: current() and origin == preview_owner(browser, project))
    layout.append(ui.label(path, "small"))
    options = gtk.DropDown.new_from_strings([f["label"] for f in fields])
    if snapshot["view"]["kind"] != "text":
        layout.append(options)
    editor = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR)
    buf = editor.get_buffer()
    layout.append(ui.scroll(editor))
    name = gtk.Entry(
        text=source.stem + tr(" copy", " 副本") + source.suffix, placeholder_text=tr("New name", "新名称")
    )
    layout.append(name)
    message = ui.label("", "small", True)
    layout.append(message)
    changes = {}
    selected = 0
    confirmation = None
    closing = False

    def read():
        field = fields[selected]
        new = buf.get_text(*buf.get_bounds(), False)
        if new == field["text"]:
            changes.pop(field["id"], None)
        else:
            changes[field["id"]] = new

    def select(*_):
        nonlocal selected
        if options.get_selected() >= len(fields):
            return
        read()
        selected = options.get_selected()
        field = fields[selected]
        buf.set_text(changes.get(field["id"], field["text"]))

    buf.set_text(fields[0]["text"])
    options.connect("notify::selected", select)

    def request_close(*_):
        nonlocal confirmation
        # The owner watcher must always be able to close a revoked view.
        if closing or not active():
            return False
        if confirmation is not None or not layout.get_sensitive():
            return True
        read()
        if not changes:
            return False

        focus = dialog.get_focus()
        prompt, actions = w.modal(
            tr("Discard Unsaved Changes?", "放弃未保存的更改？"), parent=dialog, width=420, height=190
        )
        confirmation = prompt

        def resume(*_):
            nonlocal confirmation
            if confirmation is prompt:
                confirmation = None
                if not closing and active():
                    if focus and (focus == name or focus.is_ancestor(name)):
                        name.grab_focus_without_selecting()
                    else:
                        editor.grab_focus()

        def discard():
            nonlocal closing
            if confirmation is prompt and active():
                closing = True
                prompt.close()
                dialog.close()

        prompt.connect("unrealize", resume)
        keep = ui.button(tr("Keep Editing", "继续编辑"), prompt.close, style="primary")
        actions.append(keep)
        actions.append(ui.button(tr("Discard Changes", "放弃更改"), discard, style="destructive-action"))
        keep.grab_focus()
        return True

    def close_confirmation(*_):
        if w.copy_guard is request_close:
            w.copy_guard = None
        # The owner watcher can tear down the editor before GTK destroys its transient.
        if confirmation is not None:
            confirmation.close()

    # The window manager can target the parent directly, bypassing the modal.
    w.copy_guard = request_close
    dialog.connect("unrealize", close_confirmation)
    dialog.connect("close-request", request_close)

    def commit():
        if closing or confirmation is not None or not active() or not layout.get_sensitive():
            return
        read()
        if not changes:
            message.set_text(tr("Make a change first.", "请先修改内容。"))
            return
        leaf = name.get_text()
        if len(leaf.encode()) > 255 or sum(len(x.encode()) for x in changes.values()) > 131072:
            message.set_text(tr("Name or content too long", "名称或内容过长"))
            return
        # GTK may collapse the selection while the editor is insensitive.
        cursor = buf.get_iter_at_mark(buf.get_insert()).get_offset()
        anchor = buf.get_iter_at_mark(buf.get_selection_bound()).get_offset()
        layout.set_sensitive(False)
        message.set_text(tr("Saving…", "正在保存…"))

        def finish(target):
            nonlocal closing
            if not active():
                return
            if not target:
                layout.set_sensitive(True)
                buf.select_range(buf.get_iter_at_offset(cursor), buf.get_iter_at_offset(anchor))
                message.set_text(
                    tr(
                        "Check the original, edits and new filename. Reload before retrying if the source changed.",
                        "请检查原件、修改内容和新文件名。原件有变时请先重新加载。",
                    )
                )
                return
            closing = True
            dialog.close()
            open_copy(browser, project, target)

        w.async_call(
            lambda: local.copy_document(w.root, project, path, snapshot, leaf, changes.copy(), active,
                                        receipt=True), finish
        )

    layout.append(ui.button(tr("Save a copy", "另存副本"), commit, "document-save-as", "primary"))


def allowed(w, project):
    return any(p["id"] == project and p["files"] for p in (w.state or {}).get("projects", []))


def save_thread(w, ui, task):
    project, cid = task["projectID"], task["id"]
    if not allowed(w, project):
        return
    tr = ui.tr
    origin = w.generation, w.page
    dialog, col = w.modal(tr("Export conversation", "导出会话"), width=475, height=335)
    active = watch(w, ui, dialog, lambda: origin == (w.generation, w.page) and allowed(w, project))
    folder = next(p["folder"] for p in w.state["projects"] if p["id"] == project)
    col.append(ui.label(folder, "small", True))
    name = ui.gtk.Entry(text=tr("Conversation.md", "会话.md"))
    col.append(name)
    note = ui.label(
        tr("Save messages as .md or .txt in this project.", "以 .md 或 .txt 保存对话正文到此项目。"), "small", True
    )
    col.append(note)

    def save():
        leaf = name.get_text()
        col.set_sensitive(False)

        def run():
            try:
                return local.export(w.root, project, cid, task["title"], leaf, ui.zh, active)
            except ValueError:
                return False

        def finish(value):
            if not active():
                return
            col.set_sensitive(True)
            if value is False:
                note.set_text(
                    tr("Check format and size (8 MiB, 4096 turns).", "请检查格式和大小（最多 8 MiB、4096 轮）。")
                )
            elif not value:
                note.set_text(tr("Check access, name and conversation version.", "请检查权限、文件名和会话版本。"))
            else:
                dialog.close()
                w.open_space(project)
                if w.page == "files" and w.space_files.project == project and value[1] <= 131072:
                    w.space_files.open(project, "", value[0])

        w.async_call(run, finish)

    col.append(ui.button(tr("Save", "保存"), save, "document-save-as", "primary"))


class Reader:
    """Inline reader. Retain the normal feed and draft below the current lookup."""

    def __init__(self, w, ui):
        self.w, self.ui = w, ui
        gtk, tr = ui.gtk, ui.tr
        self.layout = ui.box(True, 8, visible=False, vexpand=True)
        bar = ui.box(spacing=4)
        self.entry = gtk.SearchEntry(placeholder_text=tr("Find in conversation", "查找当前会话"), hexpand=True)
        self.entry.connect("stop-search", lambda *_: self.close())
        self.entry.connect("activate", lambda *_: self.move(1) if self.hits else self.lookup())
        self.entry.connect("search-changed", self.lookup)
        self.entry.connect("changed", self.invalidate)
        self.count = ui.label("", "small")
        bar.append(self.entry)
        bar.append(self.count)
        bar.append(ui.button(tr("Previous match", "上一处"), lambda: self.move(-1), "go-up", only=True))
        bar.append(ui.button(tr("Next match", "下一处"), lambda: self.move(1), "go-down", only=True))
        bar.append(ui.button(tr("Close search", "关闭查找"), self.close, "window-close", only=True))
        self.layout.append(bar)
        self.status = ui.label("", "small", True)
        self.layout.append(self.status)
        self.view = gtk.TextView(
            editable=False,
            cursor_visible=False,
            wrap_mode=gtk.WrapMode.WORD_CHAR,
            left_margin=12,
            right_margin=12,
            top_margin=12,
            bottom_margin=12,
        )
        self.buffer = self.view.get_buffer()
        self.mark = self.buffer.create_tag("hit", background="#3478ee", foreground="white")
        self.layout.append(ui.scroll(self.view))
        self.use = message_menu.menu(
            ui, self.view, self.actions, tr("Match actions", "匹配项操作")
        )
        bar.append(self.use)
        self.cancel = Event()
        self.origin = self.center = None
        self.invalidate()

    def invalidate(self, *_):
        self.cancel.set()
        self.cancel = Event()
        self.hits = []
        self.turns = []
        self.pos = -1
        self.count.set_text("")
        self.status.set_text("")
        self.buffer.set_text("")
        self.use.set_sensitive(False)

    def close(self):
        w = self.w
        restore = self.current()
        self.origin = self.center = None
        self.invalidate()
        self.layout.set_visible(False)
        self.entry.set_text("")
        self.w.earlier.sync()
        self.w.restore_scroll()
        if restore:
            mark, w.saved_selection = w.saved_selection, None
            if not w.edit or not w.input.get_mapped():
                return
            w.input.grab_focus()
            if mark and mark[0] == w.edit["operationID"]:
                w.buf.select_range(w.buf.get_iter_at_offset(mark[1]), w.buf.get_iter_at_offset(mark[2]))

    def show(self, query="", target=None, *, center=None):
        w = self.w
        if w.page != "task" or not w.snapshot or w.busy:
            return
        browser = w.inspector.browser if w.inspector_open else None
        detail = w.inspector if w.inspector_open and not browser and target and center else None
        if detail:
            # A message hit may reveal a compact conversation, but cannot
            # replace a modal review, an editor or a different task's panel.
            if w.copy_guard or not detail.allowed() or not local.same_head(center, w.snapshot):
                return
            if detail.bound:
                if detail.bound != task_inspector.owner(w):
                    return
            else:
                files = w.task_files
                if (files.preedit or files.owner != (w.project, w.task)
                        or files.project != w.project or w.project not in files.permitted()):
                    return
            if w.compact_detail:
                w.close_inspector()
                w.body.set_visible(True)
        elif browser:
            if not browser.active():
                return
            if w.compact_detail or browser.expanded:
                # Ctrl+F belongs to the webpage. Only an explicit message hit
                # may reveal the conversation behind a full-width browser.
                if (not target or not center or not local.same_head(center, w.snapshot)
                        or not w.inspector.allowed()):
                    return
                if browser.expand.get_visible():
                    # The existing layout control is hidden below split width.
                    browser.expanded = False
                    w.layout_key = None
                else:
                    w.close_inspector()
                w.body.set_visible(True)
        if not self.origin:
            if browser:
                # The browser already owns the X11 selection guard.
                w.remember(selection=False)
            else:
                mark = w.draft_values() if w.edit else None
                w.remember()
                if mark:
                    w.saved_selection = (mark["operationID"], mark["cursor"], mark["anchor"])
                if not detail:
                    w.close_inspector()
        self.origin = (w.project, w.task, w.generation)
        self.target, self.center = target, center
        self.layout.set_visible(True)
        w.earlier.sync()
        same_query = self.entry.get_text() == query
        if not same_query:
            self.entry.set_text(query)
        self.entry.grab_focus()
        if same_query or not query:
            self.lookup()

    def current(self):
        w = self.w
        return (
            not w.closed
            and w.page == "task"
            and self.origin == (w.project, w.task, w.generation)
            and bool(w.snapshot)
            and (not self.center or local.same_head(self.center, w.snapshot))
        )

    def lookup(self, *_):
        self.invalidate()
        if not self.current():
            return
        w, tr = self.w, self.ui.tr
        project, task, _ = self.origin
        query = self.entry.get_text()
        active, center = self.cancel, self.center
        if not query.strip():
            self.status.set_text(tr("Enter text to find", "输入查找内容"))
            return
        # The initial jump is bound to the exact search result. Only a new
        # lookup after a verified landing can use a refreshed version. Keep
        # center filtering, and never retarget a pending copy or reuse action.
        if center and self.target is None:
            for row in (w.state or {}).get("tasks", []):
                if local.same_head(center, row) and row.get("version", 0) > center["version"]:
                    center = dict(row, searchQuery=center.get("searchQuery"))
                    break
        self.status.set_text(tr("Searching…", "正在查找…"))

        def work():
            try:
                return local.search(w.root, project, task, query, lambda: not active.is_set(), center=center)
            except ValueError:
                return False

        def finish(data):
            if active.is_set() or not self.current():
                return
            if data is False:
                self.status.set_text(
                    tr(
                        "Check limits: 256 characters, 10,000 matches, 4096 turns, 8 MiB.",
                        "请检查上限：256 字、1 万处、4096 轮、8 MiB。",
                    )
                )
                return
            if not data or not data[2]:
                self.status.set_text(
                    tr("No matches", "无匹配") if data else tr("Reload the conversation", "请重新打开会话")
                )
                return
            self.center = center
            self.turns, self.stamp, self.hits = data
            field = center.get("searchField") if center and center.get("searchQuery") == query else None
            self.pos = next((i for i, h in enumerate(self.hits)
                             if self.turns[h[0]]["id"] == self.target and (not field or h[1] == field)), 0)
            self.target = None
            self.display()

        w.async_call(work, finish)

    def actions(self, point):
        if not self.hits or not self.current():
            return None, False, False
        token, pos, run = self.cancel, self.pos, self.w.snapshot.get("run")
        n, field, *_ = self.hits[pos]
        if point is not None:
            # A pointer targets the actual message. The toolbar and keyboard target the current hit.
            x, y = self.view.window_to_buffer_coords(self.ui.gtk.TextWindowType.WIDGET, *point)
            valid, where = self.view.get_iter_at_location(x, y)
            if not valid:
                return None, False, False
            field = "answer" if where.get_offset() >= self.answer_at else "prompt"
        if not self.turns[n][field]:
            return None, False, False

        def apply(reuse):
            if not token.is_set() and self.current() and pos == self.pos:
                if reuse and (not self.editable() or run != self.w.snapshot.get("run")):
                    return
                self.move(0, "reuse" if reuse else "copy", field)

        return apply, self.editable(), bool(self.w.contents())

    def editable(self):
        w = self.w
        return bool(w.edit and w.input.get_editable() and not w.busy and not w.composing and not w.draft_editor)

    def move(self, direction, action=None, field=None):
        if not self.hits or not self.current():
            return
        w = self.w
        project, task, _ = self.origin
        self.cancel.set()
        active = self.cancel = Event()
        stamp, center, run = self.stamp, self.center, w.snapshot.get("run")
        self.pos = (self.pos + direction) % len(self.hits)
        self.use.set_sensitive(False)

        def finish(ok):
            if active.is_set() or not self.current():
                return
            if not ok:
                self.invalidate()
                self.status.set_text(self.ui.tr("Conversation changed. Search again.", "会话已更改，请重新查找。"))
            elif action:
                n = self.hits[self.pos][0]
                value = self.turns[n][field]
                self.use.set_sensitive(True)
                if action == "copy":
                    w.win.get_clipboard().set(value)
                elif self.editable() and run == w.snapshot.get("run"):
                    self.close()
                    w.reuse(value)
            else:
                self.display()

        w.async_call(lambda: local.recheck(w.root, project, task, stamp, lambda: not active.is_set(), center=center), finish)

    def display(self):
        n, key, start, end = self.hits[self.pos]
        turn = self.turns[n]
        tr = self.ui.tr
        prefix = tr("You", "你") + "\n"
        middle = "\n\nFloe\n"
        body = prefix + turn["prompt"] + middle + turn["answer"]
        self.answer_at = len(prefix) + len(turn["prompt"]) + len(middle)
        offset = self.answer_at if key == "answer" else len(prefix)
        self.count.set_text(f"{self.pos + 1}/{len(self.hits)}")
        caption = tr("Turn ", "轮次 ") + str(n + 1) + "/" + str(len(self.turns))
        if turn["status"] == "interrupted":
            caption += " · " + tr(*task_inspector.STATES["interrupted"])
        self.status.set_text(caption)
        self.buffer.set_text(body)
        left = self.buffer.get_iter_at_offset(offset + start)
        right = self.buffer.get_iter_at_offset(offset + end)
        self.buffer.apply_tag(self.mark, left, right)
        self.buffer.place_cursor(left)
        self.view.scroll_to_mark(self.buffer.get_insert(), 0.08, True, 0, 0.32)
        self.use.set_sensitive(True)
