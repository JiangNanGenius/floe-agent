# SPDX-License-Identifier: MPL-2.0
"""A confirmed native plan links to a separate Agent task, never to the composer."""

import uuid

from store import Reject, check, encode, uid


def action(detail):
    if not detail:
        return
    if detail.get("taskMode") == "agent" and detail.get("sourcePlan"):
        return "back"
    if detail.get("taskMode") != "plan" or not detail.get("plan"):
        return
    if detail.get("executionTask"):
        return "open"
    if (
        detail.get("canExecutePlan") is True and detail.get("status") == "completed"
        and not detail.get("archived") and not detail.get("modelChanged")
        and isinstance(detail.get("planRevision"), str) and detail["planRevision"]
    ):
        return "execute"


def presentation_key(detail):
    """Only view state. A new run, approval scope or revision starts expanded."""
    if action(detail) == "execute":
        return (detail["projectID"], detail["id"], detail["run"], detail["planRevision"])


def resolve(call, original):
    """Read first even on a manual retry. Never repeat a mutation after a lost reply."""
    project, task = original["projectID"], uid(original["id"])

    def read(key):
        row = call(action="compose", mode="read", task=uid(key), projectID=project)
        check(row["id"] == key and row["projectID"] == project)
        return row

    current = read(task)
    check(current["run"] == original["run"])
    route = action(original)
    if route == "back":
        check(action(current) == route and current["sourcePlan"] == original["sourcePlan"])
        target = read(current["sourcePlan"])
        check(action(target) == "open" and target["executionTask"] == current["thread"])
        return target["id"]

    check(route in ("open", "execute") and current["taskMode"] == "plan")
    check(current["plan"] == original["plan"])
    if route == "open":
        check(current["executionTask"] == original["executionTask"])
    elif action(current) == "execute":
        check(current["planRevision"] == original["planRevision"])
        # The same explicit retry after an application restart uses the same UUID.
        fields = dict(task=task, run=current["run"], projectID=project, planRevision=current["planRevision"])
        operation = uuid.uuid5(uuid.NAMESPACE_URL, "floe:executePlan:" + encode(fields).decode())
        try:
            call(action="compose", mode="executePlan", **fields, operationID=str(operation).upper(), confirmed=True)
        except (OSError, ValueError, Reject):
            pass
        current = read(task)
        check(current["run"] == original["run"] and current.get("plan") == original["plan"])
    check(action(current) == "open")
    target = read(current["executionTask"])
    check(action(target) == "back" and target["sourcePlan"] == task)
    return target["id"]


class PlanActions:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        self.inline = ui.box()
        self.row = ui.box()
        self.inline.append(self.row)
        self.bound = self.awaiting = self.key = None
        self.dismissed = set()
        self.top = ui.box(True)
        self.top.set_visible(False)
        self.top.set_margin_top(12)
        self.card = ui.box(True, 6)
        self.card.add_css_class("card")
        self.top.append(self.card)
        tr = ui.tr
        self.reopen = ui.button(tr("Review Plan", "查看待确认计划"), lambda: self.toggle(False), "view-list")
        self.reopen.set_halign(ui.gtk.Align.START)
        self.top.append(self.reopen)
        header = ui.box(spacing=6)
        header.append(ui.label(tr("Plan", "计划"), "title", hexpand=True))
        header.append(ui.label(tr("Awaiting confirmation", "等待确认"), "small"))
        self.close = ui.button(tr("Close plan card", "关闭计划卡片"), lambda: self.toggle(True),
                               "window-close", only=True)
        self.close.set_size_request(44, 44)
        header.append(self.close)
        self.card.append(header)
        self.summary = ui.label("")
        self.card.append(self.summary)
        self.details = ui.gtk.Expander(label=tr("Plan details", "计划详情"))
        self.body = ui.label("", "answer", True, selectable=True)
        self.scroll = ui.gtk.ScrolledWindow(child=self.body, propagate_natural_height=True,
                                            max_content_height=230, hscrollbar_policy=ui.gtk.PolicyType.NEVER)
        self.details.set_child(self.scroll)
        self.card.append(self.details)
        window.feed.connect("notify::visible", lambda *_: self.layout())

    def toggle(self, hide):
        if not self.key or self.w.busy or self.w.page != "task" or self.w.temp:
            return
        if hide:
            self.dismissed.add(self.key)
        else:
            self.dismissed.discard(self.key)
        self.layout()
        (self.reopen if hide else self.close).grab_focus()

    def layout(self):
        visible = self.key is not None and self.w.feed.get_visible()
        hidden = self.key in self.dismissed
        self.top.set_visible(visible)
        self.card.set_visible(visible and not hidden)
        self.reopen.set_visible(visible and hidden)
        self.top.set_sensitive(not self.w.busy)
        self.inline.set_visible(not self.key and self.row.get_visible())

    def mount(self, detail):
        key = presentation_key(detail)
        if self.key != key:
            self.key = key
            plan = detail["plan"] if key else ""
            self.summary.set_text(plan.strip().split("\n", 1)[0])
            self.body.set_text(plan)
            self.details.set_expanded(False)
            self.scroll.get_vadjustment().set_value(0)
            destination = self.card if key else self.inline
            if self.row.get_parent() != destination:
                self.row.get_parent().remove(self.row)
                destination.append(self.row)
        self.layout()

    def render(self, detail):
        w, ui, tr = self.w, self.ui, self.ui.tr
        route = action(detail) if (w.state or {}).get("planExecution") is True else None
        if not route or detail.get("projectID") != w.project or not w.scope_available(w.state, w.project):
            if self.bound is not None:
                ui.clear(self.row)
            self.bound = None
            self.row.hide()
            self.mount(None)
            return
        self.row.set_visible(True)
        self.mount(detail)
        self.row.set_sensitive(not w.busy)
        identity = (
            w.generation, w.task, route, detail["run"], detail.get("planRevision"),
            detail.get("plan"), detail.get("executionTask"), detail.get("sourcePlan"),
        )
        if self.bound == identity:
            return
        self.bound = identity
        ui.clear(self.row)
        name = {
            "execute": tr("Confirm and execute plan", "确认并执行计划"),
            "open": tr("View execution", "查看执行任务"),
            "back": tr("Back to plan", "返回原计划"),
        }[route]
        item = ui.button(name, lambda: self.open(detail, identity), style="primary" if route == "execute" else "")
        self.row.append(item)

    def recovered(self):
        # The first healthy refresh after an uncertain acknowledgement can
        # navigate to an existing receipt only. Do not post from a refresh.
        w = self.w
        token = self.awaiting
        if not token or not w.state:
            return
        self.awaiting = None
        row = w.snapshot
        if (
            self.bound and w.page == "task" and action(row) == "open"
            and token == (w.generation, w.project, w.task, row["run"])
            and not w.reader.origin and not w.inspector_open and not w.composing
        ):
            self.open(row, self.bound)

    def open(self, detail, identity):
        w, tr = self.w, self.ui.tr
        if (
            w.busy or w.closed or w.temp or w.page != "task"
            or self.bound is not identity or not self.row.get_mapped()
            or w.task != detail["id"] or w.project != detail["projectID"]
            or not w.flush()
        ):
            return
        self.awaiting = None
        w.busy = True
        w.generation += 1
        generation = w.generation
        w.render()
        w.input.set_editable(False)

        def finish(target):
            w.busy = False
            if generation != w.generation or w.page != "task" or w.task != detail["id"]:
                w.render()
                return
            w.render()
            if target:
                w.select(detail["projectID"], target, history=True)
            else:
                if action(detail) == "execute":
                    self.awaiting = (generation, w.project, w.task, detail["run"])
                w.banner.set_text(tr("Could not confirm. Check the original plan.", "尚未确认，请核对原计划。"))
                w.refresh()

        w.async_call(lambda: resolve(w.call, detail), finish)
