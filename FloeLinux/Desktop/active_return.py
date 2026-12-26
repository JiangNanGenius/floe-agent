# SPDX-License-Identifier: MPL-2.0
"""Navigate to a resident task. Never send, resolve a card, or retry a run."""

import sqlite3

import local_reading
from store import Reject, Store
from workbench import activity, get_task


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


def valid(root, item, *, card=None):
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            marker = item.get("activeHere" if card is None else "pendingID")
            if not marker or activity(store, db, item) != marker:
                return False
            return card is None or get_task(store, db, item["id"]).get("card") == card
    except (OSError, Reject, ValueError, sqlite3.Error):
        return False


def compact_header(w):
    return bool(w.layout_key and w.layout_key[0] < 660
                and (w.page == "files" or (w.page == "task" and w.task)))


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
        compact = compact_header(w)
        if not rows:
            if self.fingerprint:
                self.cancel()
                self.fingerprint = ()
                self.button.set_visible(False)
                self.button.set_tooltip_text(None)
                self.button.reset_property(ui.gtk.AccessibleProperty.DESCRIPTION)
            return
        if len(rows) == 1:
            title = ui.tr("Return to Running Task", "返回正在运行的任务")
            caption, icon = self.status(rows[0])
        else:
            title = ui.tr("Running in Background", "后台任务")
            caption, icon = str(len(rows)), "view-list"
        hint = ""
        if compact and len(rows) == 1:
            row = rows[0]
            project = next((p for p in w.state["projects"] if p["id"] == row["projectID"]), None)
            scope = w.project_name(project) if project else ui.tr("No project", "无项目")
            name = " ".join(local_reading.visible(row["title"]).split()) or ui.tr("Conversation", "会话")
            hint = " · ".join((name, scope, caption))
        tooltip = title + "\n" + hint if hint else title
        if keys == self.fingerprint and compact == self.compact and self.button.get_tooltip_text() == tooltip:
            return
        self.fingerprint, self.compact = keys, compact
        if self.menu:
            self.menu.popdown()
        self.button.set_visible(True)
        line = ui.box(spacing=5)
        if icon:
            line.append(ui.gtk.Image.new_from_icon_name(icon + "-symbolic"))
        else:
            line.append(ui.gtk.Spinner(spinning=True))
        if not compact or len(rows) > 1:
            line.append(ui.label(caption, "small"))
        self.button.set_child(line)
        self.button.set_tooltip_text(tooltip)
        prop = ui.gtk.AccessibleProperty
        self.button.update_property([prop.LABEL, prop.DESCRIPTION], [title, hint])

    def allowed(self):
        w = self.w
        return not (
            w.closed
            or w.busy
            or w.composing
            or w.temp
            or w.recovery.menu is not None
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
                # GTK returns focus to the anchor as the popover closes.
                # Do this before capturing the user's navigation intent.
                self.button.grab_focus()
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
                w.win.get_focus(),
                w.selection.scope if w.page == "center" else None,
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
            if w.win.get_focus() == self.button:
                # This button can disappear when the target becomes current.
                w.win.set_focus(None)
            w._switch(row["projectID"], row["id"], True)
            if w.page != "task" or (w.project, w.task) != (row["projectID"], row["id"]):
                return
            if source[0] == "center":
                w.center_return = True
                w.header()
            w.request_draft_focus(row)

        w.async_call(lambda: w.call(action="desktop"), finish)


def pending_row(w, state):
    """Only the exact live card of the current conversation."""
    t = w.snapshot
    if (
        w.closed or w.temp or w.page != "task"
        or not state or not t or t.get("status") != "waiting" or t.get("nextTask")
        or t.get("archived") or not t.get("pendingID")
        or t.get("pending") not in ("question", "approval")
        or t.get("id") != w.task or t.get("projectID") != w.project
        or not w.scope_available(state, w.project)
    ):
        return None
    for row in state["tasks"]:
        if (
            row["id"] == w.task and row.get("activeHere") == t["pendingID"]
            and row["status"] == "waiting" and not row.get("archived") and not row.get("stopping")
            and all(row.get(k) == t.get(k) for k in ("run", "thread", "projectID", "pending"))
        ):
            return row
    return None


def obscured(w):
    if w.compact_detail or not w.feed.get_mapped():
        return True
    if not w.actions.get_mapped() or not w.actions.get_height():
        return False  # wait for the new card to be allocated
    ok, bounds = w.actions.compute_bounds(w.feed)
    return ok and (bounds.get_y() < 0 or bounds.get_y() + bounds.get_height() > w.feed.get_height())


class Pending:
    """Offer the existing review when the inline card is hidden or out of view."""

    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        self.slot = ui.box(visible=False)
        self.key = self.request = None
        self.drafts = {}
        self.positions = {}

    def prune(self):
        # Positions and partial answers belong only to this window and live requests.
        if self.drafts or self.positions:
            live = {(t["projectID"], t["id"], t["run"], t["activeHere"]): t["pending"]
                    for t in (self.w.state or {}).get("tasks", [])
                    if t.get("activeHere") and t.get("pending") in ("question", "approval")
                    and not t.get("archived") and not t.get("stopping")}
            for key in list(self.drafts):
                if live.get(key) != "question":
                    del self.drafts[key]
            for key in self.positions.keys() - live.keys():
                del self.positions[key]

    def clear(self):
        if self.key:
            self.key = self.request = None
            self.slot.set_visible(False)
            self.ui.clear(self.slot)

    def current(self, state):
        w = self.w
        row = pending_row(w, state)
        if row and obscured(w):
            # Search hits replace the feed without opening the inspector.
            # Crossing either view boundary invalidates an outstanding read.
            return (w.generation, w.inspector_open, w.compact_detail,
                    w.reader.origin, w.earlier.origin, compact_header(w), identity(row))
        return None

    def sync(self):
        w, ui = self.w, self.ui
        key = self.current(w.state)
        if self.key == key:
            return
        self.clear()
        if key:
            self.key = key
            question = w.snapshot["pending"] == "question"
            caption = ui.tr("Question", "待回答") if question else ui.tr("Approval", "待审批")
            icon = "dialog-question" if question else "document-edit"
            button = ui.button(caption, lambda: self.open(button), icon, "primary", compact_header(w))
            self.slot.append(button)
            self.slot.set_visible(True)

    def open(self, button):
        w = self.w
        if (self.request or button != self.slot.get_first_child() or not button.get_mapped()
                or not self.key or self.key != self.current(w.state) or not w.inspector.allowed()):
            return
        token = self.request = object()

        def still_pending(state):
            if self.request is not token:
                return False
            self.request = None
            if not w.inspector.allowed() or self.key != self.current(w.state):
                return False
            if self.key != self.current(state) or not valid(w.root, pending_row(w, state)):
                w.refresh()
                return False
            return True

        w.review(still_pending)
