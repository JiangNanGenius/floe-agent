# SPDX-License-Identifier: MPL-2.0
"""Native read-only inspector. No new task, browser or device endpoints."""

from collections import Counter
from dataclasses import dataclass
import math
import sqlite3
import time
from threading import Event

import conversation_mode as modes
import goal
import task_changes as changes
import local_reading
import web_scope
from store import Store, Reject, check, uid
from workbench import LOCAL, get_task

PAGE = 8
ERRORS = (OSError, Reject, sqlite3.Error, ValueError, TypeError, KeyError, AttributeError, RecursionError)
STATES = {
    "queued": ("Queued", "排队中"),
    "running": ("Running", "执行中"),
    "waiting": ("Waiting", "等待中"),
    "question": ("Waiting for answer", "待回答"),
    "approval": ("Waiting for approval", "待审批"),
    "cancelling": ("Stopping", "正在停止"),
    "completed": ("Completed", "已完成"),
    "cancelled": ("Cancelled", "已取消"),
    "failed": ("Failed", "失败"),
    "blocked": ("Blocked", "已阻止"),
    "interrupted": ("Interrupted", "已中断"),
    "paused": ("Paused", "已暂停"),
    "pausing": ("Pausing", "正在暂停"),
    "checking": ("Checking", "核查中"),
    "stopped": ("Stopped", "已停止"),
    "review": ("Needs review", "待核对"),
    "verified": ("Verified", "已验收"),
    "incomplete": ("Incomplete", "未完成"),
}
TOOLS = {
    "files.list": ("List files", "列出文件"),
    "files.read": ("Read file", "读取文件"),
    "files.create": ("Create file", "创建文件"),
    "files.edit": ("Edit file", "编辑文件"),
    "user.question": ("Question", "提问"),
    "plan.submit": ("Submit plan", "提交计划"),
    "exec.shell": ("Command", "命令"),
    "other": ("Tool", "工具"),
}


def owner(w):
    t = w.snapshot
    if (
        w.closed
        or w.page != "task"
        or w.temp
        or not w.task
        or not t
        or not w.state
        or t.get("id") != w.task
        or t.get("projectID") != w.project
        or t.get("archived")
        or not w.scope_available(w.state, w.project)
        or not t.get("run")
        or not t.get("thread")
    ):
        return None
    return w.project, w.task, t["run"], t["thread"], w.generation


@dataclass(frozen=True)
class Home:
    """A local editor route only. Never accepted as a task/run identifier."""
    project: str | None
    generation: int


def route(w):
    if w.task is not None:
        return owner(w)
    if (w.closed or w.page != "task" or w.temp or w.snapshot is not None or not w.state
            or not w.edit or w.edit.get("project") != w.project or "legacy" not in w.edit
            or not w.scope_available(w.state, w.project) or w.goals.creating):
        return None
    return Home(w.project, w.generation)


def home_files(root, origin, target, saved):
    """Validate the exact picker source and destination before using the shared home text."""
    import desktop_ops
    from workbench import draft
    check(isinstance(origin, Home) and origin.project in (None, target) and target, "notShared")
    store = Store(root)
    with store.tx(timeout=0.05) as db:
        grant = desktop_ops.binding(store, db, target)
        check(grant["files"], "notShared")
        live = draft(store, origin.project, None, db=db)
        check(saved["project"] == origin.project and saved["revision"] == live["revision"]
              and saved["content"] == live["content"] and saved["files"] == live["files"], "conflict")
        return draft(store, target, None, db=db)


def current(store, db, key):
    project, task, run, thread, _ = key
    row = get_task(store, db, task)
    check(
        row["id"] == task
        and row["run"] == run
        and row.get("thread", task) == thread
        and row["grantPeer"] == row["peer"] == LOCAL
        and modes.project_id(row) == project,
        "notShared",
    )
    if "webOrigin" in row:
        web_scope.verify(store, db, row)
    check(
        not db.execute(
            "SELECT 1 FROM desktop_threads WHERE grantID=? AND thread=? AND archived=1", (row["grant"], thread)
        ).fetchone(),
        "notShared",
    )
    return row


def valid(root, key):
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            current(store, db, key)
        return True
    except ERRORS:
        return False


def timestamp(value):
    if type(value) in (int, float) and 0 < value < 253402300799 - 978307200 and math.isfinite(value):
        try:
            return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(value + 978307200))
        except (OverflowError, OSError, ValueError):
            pass
    return ""


def activity_label(tr, name, state):
    if name is None:
        return (tr("Guidance · Waiting to send", "指引 · 待传递") if state == "queued"
                else tr("Guidance · Not sent", "指引 · 未发送"))
    if state == "uncertain":
        description = tr("Outcome unconfirmed", "结果未确认")
    elif state == "failed_uncertain":
        description = tr("Failed · Outcome unconfirmed", "失败 · 结果未确认")
    else:
        description = tr(*STATES[state])
    return tr(*TOOLS[name]) + " · " + description


def summary(row):
    # Never format raw model progress, call IDs, argument data, paths or errors.
    phase = row["phase"]
    check(phase in STATES)
    if phase == "waiting":
        card = row.get("card", {})
        if "pendingQuestion" in card:
            phase = "question"
        elif "pendingApproval" in card:
            phase = "approval"
    elif row.get("goal"):
        state = goal.state(row)
        if state == "stopping":
            phase = "cancelling"
        elif state in ("paused", "pausing", "stopped", "verified", "checking", "review") or (
            state == "incomplete" and phase == "completed"
        ):
            phase = state
    counts = Counter()
    for item in row.get("activities", ()):
        name = item.get("toolName")
        state = item.get("state")
        if state in ("completed", "failed"):
            counts[(name if name in TOOLS else "other", state)] += 1
    # The worker records both a failed call and its uncertain effect in one transaction.
    # Split that count by tool, never count the same operation twice.
    for effect in row.get("uncertain", ()):
        name = effect.get("tool")
        if name not in TOOLS:
            name = "other"
        if counts[name, "failed"]:
            counts[name, "failed"] -= 1
            counts[name, "failed_uncertain"] += 1
        else:
            counts[name, "uncertain"] += 1
    if row.get("inFlight"):
        name = row["inFlight"].get("tool")
        state = "running" if row["phase"] == "running" else "uncertain"
        counts[name if name in TOOLS else "other", state] += 1
    # Only guidance still in the device queue is observable. Removal is not a delivery receipt.
    pending = sum(item.get("isGuidance") is True for item in row.get("queue", ()))
    if pending:
        counts[None, "queued" if row["phase"] in ("queued", "running", "waiting") else "unsent"] = pending
    return (phase, timestamp(row.get("started")), timestamp(row.get("updated")), tuple((key, n) for key, n in counts.items() if n))


def progress(root, key, page, active):
    project, task, run, thread, _ = key
    check(type(page) is int and 0 <= page * PAGE < local_reading.transcript.MAX_TURNS)
    store = Store(root)
    result = []
    with store.tx(timeout=0.1) as db:
        current(store, db, key)
        for index, row in enumerate(local_reading._backward(store, db, project, task, active)):
            if not index:
                check(row["run"] == run and row.get("thread", task) == thread, "notShared")
            if "webOrigin" in row:
                web_scope.verify(store, db, row)
            check(
                db.execute(
                    "SELECT 1 FROM tasks WHERE id=? AND peer=? AND grantID=? AND project=? AND run=?",
                    (uid(row["id"]), LOCAL, row["grant"], row["project"], uid(row["run"])),
                ).fetchone(),
                "notShared",
            )
            if index >= page * PAGE:
                result.append(summary(row))
                if len(result) == PAGE:
                    break
        check(active() and result)
        return tuple(result), bool(row.get("previousTask"))


def changes_for(root, key, selected=None, *, metadata=False):
    store = Store(root)
    with store.tx(timeout=0.025 if metadata else 0.1) as db:
        grant, entries = changes.records(store, db, current(store, db, key))
        check(entries and (selected is None or selected in entries), "notShared")
        preview = changes.inspect_file(grant, entries[selected], metadata=metadata) if selected else None
        return tuple(entries), preview


def available(root, key):
    try:
        return bool(changes_for(root, key, metadata=True)[0])
    except ERRORS:
        return False


class Inspector:
    browser = link_request = None

    def __init__(self, w, ui):
        self.w, self.ui = w, ui
        self.menu = self.bound = self.request = self.data = None
        self.number = 0
        self.button = ui.button(ui.tr("Task Inspector", "任务检查器"), self.open, only=True)
        icon = ui.gtk.IconPaintable.new_for_file(
            ui.gio.File.new_for_path(str(ui.HERE / "inspector-symbolic.svg")), 18, 1
        )
        self.button.set_child(ui.gtk.Image.new_from_paintable(icon))
        self.button.set_visible(False)
        self.stack = ui.gtk.Stack(hhomogeneous=False, vhomogeneous=False)
        self.stack.add_named(w.task_files.page, "files")
        page = ui.margins(ui.box(True, 10), 14)
        self.stack.add_named(page, "activity")
        self.changes = False
        self.selected = None
        bar = ui.box(spacing=3)
        self.caption = ui.label("", "title", hexpand=True)
        bar.append(self.caption)
        self.newer = ui.button(
            ui.tr("Newer turns", "较新轮次"), lambda: self.load(self.number - 1), "go-up", only=True
        )
        self.older = ui.button(
            ui.tr("Earlier turns", "较早轮次"), lambda: self.load(self.number + 1), "go-down", only=True
        )
        for button in (self.newer, self.older):
            button.set_visible(False)
            bar.append(button)
        bar.append(
            ui.button(ui.tr("Hide Inspector", "隐藏检查器"), w.hide_inspector, "window-close", only=True)
        )
        page.append(bar)
        self.rows = ui.box(True, 12)
        self.scroll = ui.scroll(self.rows)
        page.append(self.scroll)

    def dismiss(self):
        if self.menu:
            self.menu.popdown()
        self.menu = None

    def reset(self):
        self.link_request = None
        self.dismiss()
        if self.browser:
            self.browser.close()
            self.stack.remove(self.browser.page)
            self.browser = None
        if self.request:
            self.request.set()
        self.bound = self.request = self.data = self.selected = None
        self.changes = False
        self.number = 0
        self.ui.clear(self.rows)
        self.newer.set_visible(False)
        self.older.set_visible(False)

    def allowed(self):
        w = self.w
        return not (
            w.closed
            or w.busy
            or w.composing
            or any(
                d.get_visible() and d.get_modal() and d.get_transient_for() == w.win
                for d in self.ui.gtk.Window.list_toplevels()
            )
        )

    def sync(self):
        w = self.w
        key = route(w)
        self.button.set_visible(bool(key and not w.compact_detail))
        if self.menu and (self.menu_key != key or w.compact_detail):
            self.dismiss()
        if self.bound:
            if self.bound != key:
                w.close_inspector()
            elif self.browser:
                if self.browser.active():
                    self.browser.enable()
            elif not self.request:
                if self.changes:
                    self.load_changes(self.selected)
                else:
                    self.load(self.number)

    def open(self):
        w, ui = self.w, self.ui
        key = route(w)
        if self.menu or not key or w.compact_detail or not self.allowed():
            return
        import task_browser
        import schedule_panel

        self.link_request = None
        home = isinstance(key, Home)
        self.menu_key = key
        menu = self.menu = ui.gtk.Popover()
        menu.set_parent(self.button)
        if not menu.get_display().is_composited():
            menu.set_has_arrow(False)
            menu.add_css_class("running-flat")
        col = ui.box(True, 3)

        def closed(*_):
            if self.menu is menu:
                self.menu = None
            menu.unparent()

        def choose(action):
            if self.menu is not menu or not menu.get_visible():
                return
            self.dismiss()
            if key != route(w) or not self.allowed():
                return
            if action == "hide":
                w.hide_inspector()
            elif home or valid(w.root, key):
                if action == "projects":
                    w.show_projects()
                    return
                if action == "schedule":
                    schedule_panel.show(w,ui,key)
                elif action == "files":
                    if not w.inspector_open or self.bound:
                        w.toggle_inspector()
                elif action == "browser":
                    if not self.browser and service and task_browser.session(w.root, key) == service:
                        self.show(key, action, service)
                elif self.browser or not self.bound or self.changes != (action == "changes"):
                    self.show(key, action)
            else:
                w.close_inspector()
                w.refresh()

        permitted = w.task_files.permitted()
        if w.project in permitted or (home and w.project is None and permitted):
            if not home and available(w.root, key):
                col.append(ui.button(ui.tr("Changes", "变更"), lambda: choose("changes"), "document-edit"))
            col.append(ui.button(ui.tr("Files", "文件"), lambda: choose("files"), "folder"))
        service = task_browser.session(w.root, key)
        if service:
            col.append(ui.button(ui.tr("Browser", "浏览器"), lambda: choose("browser"), "web-browser"))
        if home and w.project is None:
            col.append(ui.button(ui.tr("Projects", "工作区"), lambda: choose("projects"), "folder-open"))
        if not home:
            col.append(ui.button(ui.tr("Progress", "进度"), lambda: choose("progress"), "view-list"))
        if not home and schedule_panel.available(w,key):
            col.append(ui.button(ui.tr("Scheduled Tasks","定时任务"),lambda: choose("schedule"),"appointment-new"))
        if w.inspector_open:
            col.append(ui.button(ui.tr("Hide Inspector", "隐藏检查器"), lambda: choose("hide"), "sidebar-show"))
        if col.get_first_child() is None:
            menu.unparent()
            self.menu = None
            w.refresh()
            return
        menu.set_child(col)
        menu.connect("closed", closed)
        menu.popup()

    def show(self, key, action, service=None):
        w = self.w
        if not w.flush():
            return
        w.close_inspector()
        if isinstance(key, Home):
            w.remember_home_selection()
        self.bound = key
        w.inspector_open = True
        if action == "browser":
            import task_browser

            self.browser = task_browser.Browser(self, service)
            self.stack.add_named(self.browser.page, "browser")
            self.stack.set_visible_child_name("browser")
            self.browser.entry.grab_focus()
            return
        self.stack.set_visible_child_name("activity")
        self.changes = action == "changes"
        if self.changes:
            self.caption.set_text(self.ui.tr("Changes", "变更"))
            self.load_changes(None)
        else:
            self.caption.set_text(self.ui.tr("Progress", "进度"))
            self.load(0)

    def load_changes(self, selected):
        w, ui, key = self.w, self.ui, self.bound
        if not key or key != owner(w) or not self.changes:
            return
        if self.request:
            self.request.set()
        token = self.request = Event()
        if self.data is None or selected != self.selected:
            self.data = None
            self.selected = selected
            ui.clear(self.rows)
            self.scroll.get_vadjustment().set_value(0)
            self.rows.append(ui.label(ui.tr("Loading…", "正在读取…"), "small"))

        def finish(result):
            if token.is_set() or self.request is not token or self.bound != key:
                return
            self.request = None
            if not result or key != owner(w):
                w.close_inspector()
                return
            entries, preview = result
            try:
                # Check ownership once more at delivery, without rereading the body on GTK.
                rows, state = changes_for(w.root, key, selected, metadata=True)
                if preview and state[0] != "match":
                    preview = state
                if entries != rows:
                    self.load_changes(selected)
                    return
            except ERRORS:
                w.close_inspector()
                return
            result = (entries, preview)
            if self.data == result:
                return
            self.data = result
            ui.clear(self.rows)

            def navigate(entry):
                if self.bound == key and self.data is result and self.allowed():
                    self.load_changes(entry)

            if selected:
                self.rows.append(
                    ui.button(ui.tr("All changes", "全部变更"), lambda: navigate(None), "go-previous")
                )
                self.rows.append(ui.label(selected.path, "title", True))
                status, content = preview
                self.rows.append(ui.label(ui.tr(*changes.LABELS[status]), "small", True))
                if content is not None:
                    preview = ui.label(content or ui.tr("Empty file", "空文件"), wrap=True, selectable=True)
                    w.task_files.keep_selection(preview)
                    self.rows.append(preview)
                return
            for entry in entries:
                button = ui.button(entry.path, lambda e=entry: navigate(e))
                card = ui.box(True, 5)
                card.append(ui.label(entry.path, wrap=True))
                card.append(ui.label(ui.tr(*changes.LABELS[entry.kind]), "small"))
                button.set_child(card)
                self.rows.append(button)

        w.async_call(lambda: None if token.is_set() else changes_for(w.root, key, selected), finish)

    def load(self, number):
        w, ui = self.w, self.ui
        key = self.bound
        if not key or key != owner(w) or number < 0:
            return
        if self.request:
            self.request.set()
        token = self.request = Event()
        if self.data is None:
            ui.clear(self.rows)
            self.rows.append(ui.label(ui.tr("Loading…", "正在读取…"), "small"))

        def finish(result):
            if token.is_set() or self.request is not token or self.bound != key:
                return
            self.request = None
            if key != owner(w) or not valid(w.root, key):
                w.close_inspector()
                return
            if not result:
                self.data = None
                ui.clear(self.rows)
                self.rows.append(ui.label(ui.tr("Progress unavailable", "无法读取进度"), "small", True))
                self.older.set_visible(False)
                self.newer.set_visible(self.number > 0)
                return
            if self.data == result and self.number == number:
                return
            if self.number != number:
                self.scroll.get_vadjustment().set_value(0)
            self.number, self.data = number, result
            self.draw(*result)

        w.async_call(lambda: progress(w.root, key, number, lambda: not token.is_set()), finish)

    def draw(self, rows, more):
        ui, tr = self.ui, self.ui.tr
        ui.clear(self.rows)
        self.newer.set_visible(self.number > 0)
        self.older.set_visible(more)
        for i, (phase, started, updated, activities) in enumerate(rows):
            age = self.number * PAGE + i
            if not more:
                title = tr("Turn {}", "第 {} 轮").format(len(rows) - i)
            elif not age:
                title = tr("Current turn", "本轮")
            elif age == 1:
                title = tr("Previous turn", "上一轮")
            else:
                title = tr("{} turns earlier", "往前 {} 轮").format(age)
            card = ui.box(True, 7)
            card.add_css_class("card")
            card.append(ui.label(title, "title"))
            status = ui.box(spacing=6)
            if phase in ("queued", "running", "checking", "pausing", "cancelling"):
                status.append(ui.gtk.Spinner(spinning=True))
            status.append(ui.label(tr(*STATES[phase]), wrap=True, hexpand=True))
            card.append(status)
            if started:
                card.append(ui.label(tr("Created · ", "创建 · ") + started, "small", True))
            if updated and updated != started:
                card.append(ui.label(tr("Updated · ", "更新 · ") + updated, "small", True))
            for (name, state), count in activities:
                caption = activity_label(tr, name, state)
                if count > 1:
                    caption += f" × {count}"
                card.append(ui.label(caption, wrap=True))
            self.rows.append(card)
