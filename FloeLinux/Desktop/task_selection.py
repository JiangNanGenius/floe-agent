# SPDX-License-Identifier: MPL-2.0
"""Visible, version-bound native selections. Never resolve a selection by title or position."""


def category(t):
    if t.get("pending"):
        return "pending"
    if t["needsReview"]:
        return "review"
    if t["status"] in ("running", "queued", "waiting") or t.get("stopping"):
        return "running"
    return "done" if t["status"] == "completed" else "cancelled"


def snapshot(t):
    if not t.get("canRemove") or t.get("canStop") or category(t) in ("running", "pending"):
        return None
    return dict(task=t["id"], **{k: t[k] for k in ("projectID", "run", "version", "metadata", "thread")})


class Selection:
    def __init__(self, window, ui, page):
        self.w, self.ui = window, ui
        tr, gtk = ui.tr, ui.gtk
        self.choices = {
            "": tr("All statuses", "全部状态"),
            "pending": tr("Needs attention", "待处理"),
            "review": tr("Review needed", "需核对"),
            "running": tr("Running", "执行中"),
            "done": tr("Completed", "已完成"),
            "cancelled": tr("Cancelled", "已取消"),
        }
        self.chosen = {}
        self.rows = {}
        self.marks = {}
        self.editing = self.syncing = self.applying = False
        self.scope = None
        self.status = gtk.DropDown.new_from_strings(list(self.choices.values()))
        self.status.update_property([gtk.AccessibleProperty.LABEL], [tr("Task status", "任务状态")])
        self.status.connect("notify::selected", self.filter)
        row = ui.box(spacing=5, margin_start=14, margin_end=14, margin_top=8)
        row.append(self.status)
        self.count = ui.label("", "small", hexpand=True)
        row.append(self.count)
        from schedule_panel import show_center, show_followups
        self.schedules = ui.button(tr("Scheduled Tasks", "定时任务"), lambda: show_center(window, ui),
                                   "appointment-new")
        row.append(self.schedules)
        self.follow_owner = None
        self.follow_route = object()
        self.followups = ui.button(tr("Project Follow-ups", "项目跟进"), lambda: show_followups(window, ui),
                                   "folder")
        self.followups.set_visible(False)
        row.append(self.followups)
        self.enter = ui.button(tr("Select", "选择"), self.toggle)
        self.done = ui.button(tr("Done", "完成"), self.toggle)
        self.all = ui.button(tr("Select all", "全选"), self.toggle_all)
        self.none = ui.button(tr("Deselect all", "取消全选"), self.toggle_all)
        self.archive = ui.button(tr("Archive", "归档"), self.apply, style="primary")
        self.restore = ui.button(tr("Restore", "恢复"), self.apply, style="primary")
        for b in (self.enter, self.all, self.none, self.archive, self.restore, self.done):
            row.append(b)
        page.append(row)
        self.device_owner = None
        self.devices = ui.button(tr("Tasks from Devices", "来自设备的任务"),
                                 lambda: show_followups(window, ui, devices=True), "computer")
        self.devices.set_visible(False)
        self.devices.set_margin_start(14)
        self.devices.set_margin_end(14)
        page.append(self.devices)
        self.notice = ui.label(
            "", "small", wrap=True, margin_start=16, margin_top=6, margin_end=16, visible=False
        )
        page.append(self.notice)

    def tell(self, value=""):
        self.notice.set_text(value)
        self.notice.set_visible(bool(value))

    def reset(self):
        self.follow_route = object()
        self.editing = False
        self.chosen.clear()
        self.tell()

    def filter(self, *_):
        if self.w.center and not self.applying:
            self.w.show_overview()

    def current_scope(self):
        w = self.w
        status = tuple(self.choices)[self.status.get_selected()]
        return w.center_scope, w.archived, status, w.center_find.get_text().strip(), w.search.get_text()

    def start(self):
        w = self.w
        scope = self.current_scope()
        self.key = scope[2]
        self.enabled = (w.state or {}).get("bulkArchive") is True
        from schedule_runs import device_owner, follow_owner
        all_tasks = ((w.state or {}).get("platform") == "linux" and w.center and w.center_scope is None
                     and not w.archived and not w.temp)
        self.follow_owner = follow_owner(w) if all_tasks else None
        self.device_owner = device_owner(w) if all_tasks else None
        if scope != self.scope or not self.enabled:
            self.reset()
        self.scope = scope
        self.rows.clear()
        self.marks.clear()
        self.update()

    def add(self, container, entry, task, description):
        if not self.enabled or not task:
            if self.editing:
                entry.set_sensitive(False)
            return
        ref = snapshot(task)
        key = task["id"]
        if ref:
            self.rows[key] = ref
        if not self.editing:
            return
        if not ref:
            entry.set_sensitive(False)
            return
        mark = self.ui.gtk.CheckButton(active=self.chosen.get(key) == ref, margin_start=10)
        mark.update_property([self.ui.gtk.AccessibleProperty.LABEL], [description])

        def changed(*_):
            if self.syncing or self.applying or self.rows.get(key) != ref or self.marks.get(key) != mark:
                return
            if mark.get_active():
                self.chosen[key] = ref
            else:
                self.chosen.pop(key, None)
            self.update()

        mark.connect("toggled", changed)
        self.marks[key] = mark
        container.prepend(mark)

    def finish(self):
        # A refresh must never silently upgrade a stale selection to a new run/version.
        prior = len(self.chosen)
        self.chosen = {k: v for k, v in self.chosen.items() if self.rows.get(k) == v}
        if len(self.chosen) < prior and not self.applying:
            self.tell(
                self.ui.tr(
                    "Changed or unavailable tasks were deselected.", "已取消选择有变更或不可用的任务。"
                )
            )
        self.update()

    def open(self, t, callback):
        if not self.editing:
            callback()
        elif not self.applying and t and t["id"] in self.marks:
            mark = self.marks[t["id"]]
            mark.set_active(not mark.get_active())

    def update(self):
        tr = self.ui.tr
        selected = sum(self.rows.get(k) == v for k, v in self.chosen.items())
        edit = self.editing
        full = selected and selected == len(self.rows)
        self.enter.set_visible(self.enabled and not edit)
        self.enter.set_sensitive(bool(self.rows))
        self.schedules.set_visible(not edit and bool((self.w.state or {}).get("taskSchedules")))
        self.followups.set_visible(not edit and self.follow_owner is not None)
        self.devices.set_visible(not edit and self.device_owner is not None)
        self.done.set_visible(edit)
        self.all.set_visible(edit and not full)
        self.none.set_visible(bool(edit and full))
        self.restore.set_visible(edit and self.w.archived)
        self.archive.set_visible(edit and not self.w.archived)
        self.count.set_text(tr(f"{selected} selected", f"已选 {selected} 项") if edit else "")
        for b in (self.archive, self.restore):
            b.set_sensitive(bool(selected) and not self.applying)
        for b in (self.all, self.none):
            b.set_sensitive(bool(self.rows) and not self.applying)
        for b in (self.status, self.done, self.w.center_find, self.w.overview, *self.w.filters):
            b.set_sensitive(not self.applying)

    def toggle(self):
        if self.applying:
            return
        self.editing = not self.editing
        self.chosen.clear()
        self.tell()
        self.w.show_overview()

    def toggle_all(self):
        if self.applying or not self.editing:
            return
        self.chosen = {} if self.chosen == self.rows else self.rows.copy()
        self.syncing = True
        for key, mark in self.marks.items():
            mark.set_active(key in self.chosen)
        self.syncing = False
        self.update()

    def apply(self):
        w = self.w
        if not w.center or w.busy or not self.editing or self.applying or not self.chosen:
            return
        items = [v for k, v in self.chosen.items() if self.rows.get(k) == v]
        if not items:
            return
        self.submit(items)

    def organize_one(self, task):
        w = self.w
        if not w.center or self.editing or self.applying or w.busy:
            return
        ref = snapshot(task)
        if task["archived"] == w.archived and ref and self.rows.get(task["id"]) == ref:
            self.submit([ref])

    def save_draft(self):
        w, tr = self.w, self.ui.tr
        if w.copy_guard or w.composing or not w.flush(timeout=0.05):
            self.tell(tr("Draft not saved. Tasks unchanged.", "草稿未保存，任务未更改。"))
            return False
        return True

    def submit(self, items):
        w, tr = self.w, self.ui.tr
        if self.scope != self.current_scope():
            w.show_overview()
            return
        if not self.save_draft():
            return
        action = "restore" if w.archived else "archive"
        self.applying = w.busy = True
        self.tell()
        self.update()
        w.generation += 1

        def finish(reply):
            self.applying = w.busy = False
            self.reset()
            if reply is None:
                self.tell(
                    tr(
                        "Result unknown. Check the task list before retrying.",
                        "结果未确认，请先核对列表再重试。",
                    )
                )
            else:
                n = len(reply["changed"])
                skipped = len(items) - n
                msg = (
                    tr(f"Restored {n}", f"已恢复 {n} 项")
                    if action == "restore"
                    else tr(f"Archived {n}", f"已归档 {n} 项")
                )
                if skipped:
                    msg += tr(
                        f" · {skipped} unchanged. Review before retrying.",
                        f" · {skipped} 项未更改，请核对后重试。",
                    )
                self.tell(msg)
            removed = set(reply["changed"]) if reply else set()
            if removed and w.overview_scroll.get_vadjustment().get_value() > 0:
                w.center_position = w.center_bookmark(removing=removed)
            # Let the page read resolve before a refreshed sidebar can cancel it.
            reading_page = bool(removed and w.center_pages)
            w.show_overview(removed=removed)
            if not reading_page:
                w.refresh()

        w.async_call(
            lambda: w.call(action="compose", mode="bulkOrganize", change=action, items=items), finish
        )
