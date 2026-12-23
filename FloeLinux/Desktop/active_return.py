# SPDX-License-Identifier: MPL-2.0
"""Navigate to a resident task. Never send, resolve a card, or retry a run."""

import sqlite3

import local_reading
from store import Reject, Store
from workbench import activity


def identity(row):
    # Streaming changes the content version without changing the destination.
    return tuple(
        row.get(k) for k in ("projectID", "thread", "id", "run", "status", "pending", "activeHere", "metadata")
    )


def candidates(w, state):
    if not state or w.temp or w.page not in ("task", "center", "files", "tools", "creative"):
        return []
    current = (w.snapshot or {}).get("thread")
    result = []
    for row in state["tasks"]:
        if (
            not row.get("activeHere")
            or row.get("archived")
            or row.get("stopping")
            or row["status"] not in ("waiting", "running")
            or not w.scope_available(state, row["projectID"])
        ):
            continue
        if w.page == "task" and (row["id"] == w.task or row["thread"] in (current, w.task)):
            continue
        result.append(row)
    return sorted(result, key=lambda t: not t.get("pending"))


def valid(root, item):
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            return bool(item.get("activeHere")) and activity(store, db, item) == item["activeHere"]
    except (OSError, Reject, ValueError, sqlite3.Error):
        return False


class Shortcut:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        self.button = ui.button("", self.open)
        self.button.set_visible(False)
        self.fingerprint = ()
        self.compact = False
        self.menu = self.request = None

    def cancel(self):
        self.request = None
        if self.menu:
            self.menu.popdown()

    def status(self, row):
        tr = self.ui.tr
        if row.get("pending") == "question":
            return tr("Question", "待回答"), "dialog-question"
        if row.get("pending") == "approval":
            return tr("Approval", "待审批"), "document-edit"
        return tr("Running", "执行中"), None

    def sync(self):
        w, ui = self.w, self.ui
        rows = [] if w.compact_detail else candidates(w, w.state)
        keys = tuple(identity(t) for t in rows)
        compact = bool(w.page == "files" and w.layout_key and w.layout_key[0] < 660)
        if keys == self.fingerprint and compact == self.compact:
            return
        self.fingerprint, self.compact = keys, compact
        if self.menu:
            self.menu.popdown()
        self.button.set_visible(bool(rows))
        if not rows:
            return
        if len(rows) == 1:
            title = ui.tr("Return to Running Task", "返回正在运行的任务")
            caption, icon = self.status(rows[0])
        else:
            title = ui.tr("Running in Background", "后台任务")
            caption, icon = str(len(rows)), "view-list"
        line = ui.box(spacing=5)
        if icon:
            line.append(ui.gtk.Image.new_from_icon_name(icon + "-symbolic"))
        else:
            line.append(ui.gtk.Spinner(spinning=True))
        if not compact or len(rows) > 1:
            line.append(ui.label(caption, "small"))
        self.button.set_child(line)
        self.button.set_tooltip_text(title + " · " + caption if compact and len(rows) == 1 else title)
        self.button.update_property([ui.gtk.AccessibleProperty.LABEL], [title])

    def allowed(self):
        w = self.w
        return not (
            w.closed
            or w.busy
            or w.composing
            or w.temp
            or w.selection.editing
            or (w.page == "creative" and w.art and (w.art.pending or w.art.drag))
            or (w.page == "task" and w.compact_detail)
        )

    def open(self):
        w, ui = self.w, self.ui
        if not self.allowed() or self.request or self.menu:
            return
        rows = candidates(w, w.state)
        if not rows or tuple(identity(t) for t in rows) != self.fingerprint:
            return
        if len(rows) == 1:
            self.go(rows[0])
            return
        menu = self.menu = ui.gtk.Popover()
        menu.set_parent(self.button)
        if not menu.get_display().is_composited():
            menu.set_has_arrow(False)
            menu.add_css_class("running-flat")
        panel = ui.box(True, 3, width_request=260)
        projects = {p["id"]: w.project_name(p) for p in w.state["projects"]}
        projects[None] = ui.tr("No project", "无项目")

        def closed(*_):
            if self.menu is menu:
                self.menu = None
            menu.unparent()

        def choose(row):
            if self.menu is menu and menu.get_visible():
                menu.popdown()
                self.go(row)

        for row in rows:
            name = " ".join(local_reading.visible(row["title"]).split()) or ui.tr("Conversation", "会话")
            info = projects[row["projectID"]] + " · " + self.status(row)[0]
            entry = ui.button(name, lambda t=row: choose(t))
            lines = ui.box(True, 3)
            lines.append(ui.label(name))
            lines.append(ui.label(info, "small"))
            entry.set_child(lines)
            entry.update_property([ui.gtk.AccessibleProperty.LABEL], [name + " · " + info])
            panel.append(entry)
        menu.connect("closed", closed)
        menu.set_child(panel)
        menu.popup()

    def go(self, row):
        w = self.w
        key = identity(row)
        if self.request or not self.allowed() or key not in self.fingerprint:
            return
        token = self.request = object()

        def origin():
            return (
                w.page,
                w.generation,
                w.project,
                w.task,
                (w.edit or {}).get("operationID"),
                w.inspector_open,
                w.reader.origin,
            )

        source = origin()

        def finish(state):
            if self.request is not token:
                return
            self.request = None
            if not self.allowed() or source != origin() or key not in self.fingerprint:
                return
            if state is None or not any(identity(t) == key for t in candidates(w, state)):
                w.refresh()
                return
            if not w.flush():
                return
            if not valid(w.root, row):
                w.refresh()
                return
            w._switch(row["projectID"], row["id"], True)
            if source[0] == "center" and w.page == "task":
                w.center_return = True
                w.header()

        w.async_call(lambda: w.call(action="desktop"), finish)
