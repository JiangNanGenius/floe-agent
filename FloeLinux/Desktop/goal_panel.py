# SPDX-License-Identifier: MPL-2.0
"""Owner-only goal controls. Never consume or send the ordinary composer draft."""
import uuid

import reading_panel
from store import Reject, encode


def state_name(tr, state):
    labels = {
        "working": ("Working", "执行中"), "checking": ("Checking", "核查中"),
        "pausing": ("Pausing", "暂停中"), "stopping": ("Stopping", "停止中"),
        "paused": ("Paused", "已暂停"), "review": ("Needs review", "待验收"),
        "incomplete": ("Incomplete", "未完成"), "stopped": ("Stopped", "已停止"),
        "verified": ("Verified", "已达标"),
    }
    return tr(*labels[state]) if state in labels else ""


def definition(objective, lines):
    if len(objective) > 16384 or len(lines) > 16384:
        return None
    objective = objective.strip()
    criteria = [x.strip() for x in lines.splitlines() if x.strip()]
    if (not objective or len(objective.encode()) > 8192 or not 1 <= len(criteria) <= 8
            or not all(ch.isprintable() or ch in "\n\t\r" for ch in objective)
            or len(set(criteria)) != len(criteria)
            or any(not x.isprintable() or len(x.encode()) > 1024 for x in criteria)):
        return None
    return dict(objective=objective, criteria=criteria)


def request(project, detail, change, values, binding, draft_id):
    # Identical retries of one draft or one goal revision use the same receipt.
    data = dict(action="compose", projectID=project)
    if change == "start":
        data.update(mode="goalStart", confirmed=True, modelBinding=binding,
                    objective=values["objective"], criteria=values["criteria"])
    else:
        goal = detail["goal"]
        if change not in goal["actions"] or project != detail["projectID"]:
            raise ValueError()
        data.update(mode="goalControl", change=change, task=detail["id"], run=detail["run"],
                    goalRevision=goal["revision"])
        if change == "edit":
            data.update(objective=values["objective"], criteria=values["criteria"])
        if change in ("continue", "remove", "confirm"):
            data.update(confirmed=True)
        if change == "confirm":
            checked = values["checked"]
            if not checked or len(checked) != len(goal["criteria"]) or not all(v is True for v in checked):
                raise ValueError()
            data.update(checked=checked)
    seed = [draft_id if change == "start" else None, data]
    data["operationID"] = str(uuid.uuid5(uuid.NAMESPACE_URL, "floe:goal:" + encode(seed).decode())).upper()
    return data


class Goals:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        self.creating = False
        self.bound = None
        self.card = ui.box(True, 4, margin_bottom=8)
        self.card.add_css_class("pill")
        self.review = ui.label("", "answer", True, selectable=True)
        tr = ui.tr
        self.names = dict(start=tr("Start", "开始执行"), pause=tr("Pause", "暂停"),
                          edit=tr("Edit", "编辑"), stop=tr("Stop", "停止"),
                          remove=tr("Remove goal", "移除目标"), confirm=tr("Review", "验收"))
        self.names["continue"] = tr("Continue", "继续")

    def available(self):
        return (self.w.state or {}).get("goalExecution") is True

    def render(self, detail):
        w, ui, tr = self.w, self.ui, self.ui.tr
        goal = (detail or {}).get("goal") if self.available() else None
        self.review.set_text((goal.get("review") or "") if goal else "")
        self.review.set_visible(bool(goal and goal.get("review")))
        self.card.set_visible(bool(goal))
        self.card.set_sensitive(not w.busy)
        # Read-only progress can stream without invalidating the pause button.
        key = (w.generation, w.task, goal["revision"], tuple(goal["actions"])) if goal else None
        if self.bound == key:
            return
        self.bound = key
        ui.clear(self.card)
        if not goal:
            return
        head = ui.box(spacing=8)
        head.append(ui.label(tr("Goal","目标") + " · " + state_name(tr, goal["state"]), "title"))
        objective = ui.label(goal["objective"], hexpand=True)
        objective.set_tooltip_text(goal["objective"])
        head.append(objective)
        self.card.append(head)
        criteria = ui.label("\n".join(goal["criteria"]), wrap=True, selectable=True)
        self.card.append(ui.gtk.ScrolledWindow(child=criteria, propagate_natural_height=True,
                                             max_content_height=80, hscrollbar_policy=ui.gtk.PolicyType.NEVER))
        actions = ui.box(spacing=2)
        for op in goal["actions"]:
            if op in self.names and op != "start":
                item = ui.button(self.names[op], lambda c=op: self.open(c, key),
                                 style="primary" if op == "confirm" else "")
                item.add_css_class("goal-action")
                actions.append(item)
        if goal["actions"]:
            self.card.append(actions)

    def open(self, change, key=None):
        w, ui, tr = self.w, self.ui, self.ui.tr
        starting = change == "start"
        if (not self.available() or w.busy or w.closed or w.temp or w.page != "task"
                or not w.edit or not w.flush()):
            return
        detail = w.snapshot
        if starting:
            if w.task or not self.creating:
                return
            goal = None
        else:
            if not key or key is not self.bound or not detail:
                return
            goal = detail["goal"]
            if change not in goal["actions"]:
                return
        generation, project, task = w.generation, w.project, w.task
        binding = w.state["modelBinding"]
        draft_id = w.edit["operationID"]

        def current():
            return (
                w.page == "task" and not w.temp and self.available() and w.edit
                and (generation, project, task) == (w.generation, w.project, w.task)
                and w.scope_available(w.state, project) and w.state["modelBinding"] == binding
                and (self.creating and w.edit["operationID"] == draft_id if starting else self.bound is key)
            )

        if change in ("pause", "stop"):
            if current():
                self.apply(request(project, detail, change, {}, binding, draft_id))
            return

        editing = change in ("start", "edit")
        title = tr("Set goal", "设置目标") if starting else self.names[change]
        dialog, col = w.modal(title, width=500, height=480 if editing else 390)
        active = reading_panel.watch(w, ui, dialog, current)
        checks = []
        editors = []
        locked = False
        if editing:
            def entry(name, value):
                col.append(ui.label(name))
                editor = ui.gtk.TextView(wrap_mode=ui.gtk.WrapMode.WORD_CHAR)
                editors.append(editor)
                editor.update_property([ui.gtk.AccessibleProperty.LABEL], [name])
                editor.get_buffer().set_text(value)
                holder = ui.scroll(editor)
                holder.add_css_class("compose")
                holder.set_min_content_height(75)
                col.append(holder)
                return editor.get_buffer()

            objective = entry(tr("Goal", "目标"), w.contents() if starting else goal["objective"])
            criteria = entry(tr("Acceptance criteria · one per line, up to 8", "验收条件 · 每行一项，最多 8 项"),
                             "" if starting else "\n".join(goal["criteria"]))
            hint = tr("Run once, then check read-only. You decide if the goal is met.",
                      "执行一轮，再只读核查。由你确认是否达标。") if starting else tr("Stays paused after editing.", "编辑后保持暂停。")
            if starting and w.files:
                hint += tr(" Attachments stay in the draft.", "附件保留在原草稿中。")
            col.append(ui.label(hint, "small", True))
        else:
            col.append(ui.label(goal["objective"], wrap=True))
            if change == "confirm":
                col.append(ui.label(goal["review"], wrap=True, selectable=True))
                for value in goal["criteria"]:
                    box = ui.gtk.CheckButton(child=ui.label(value, wrap=True))
                    box.update_property([ui.gtk.AccessibleProperty.LABEL], [value])
                    col.append(box)
                    checks.append(box)
            elif change == "continue":
                col.append(ui.label("\n".join(goal["criteria"]), wrap=True))
                col.append(ui.label(tr("Start a new cycle without sending the draft?", "开始新一轮，保留未发草稿？"), wrap=True))
            else:
                col.append(ui.label(tr("Remove the goal and keep the conversation, drafts and files?",
                                       "移除目标并保留会话、草稿和文件？"), wrap=True))

        error = ui.label("", "small", True)
        col.append(error)
        footer = ui.box(spacing=8)
        col.append(footer)
        footer.append(ui.button(tr("Cancel", "取消"), dialog.close))

        if editing:
            dialog.connect("close-request", lambda *_: bool(w.busy and active()))

        def saving():
            # Carry only this open form across our own generation change.
            nonlocal generation, key, locked
            generation, key = w.generation, self.bound
            locked = True
            col.set_sensitive(False)

            def complete(confirmed, refusal):
                nonlocal locked
                if not active() or not dialog.get_visible():
                    return False
                if confirmed or refusal == "notShared":
                    dialog.close()
                    return True
                col.set_sensitive(True)
                if refusal in ("conflict", "unavailable"):
                    locked = False
                    error.set_text(tr("Not saved. Review your goal and try again.",
                                      "未保存，请检查目标后重试。"))
                else:
                    # A lost reply can follow a committed start. A changed
                    # definition would issue a new operation, not recover it.
                    accept.set_sensitive(False)
                    for editor in editors:
                        editor.set_editable(False)
                    error.set_text(tr("No confirmation. Copy your text and check Task center.",
                                      "未收到确认，请复制文字后到任务中心核对。"))
                return True

            return complete

        def submit():
            if locked or not active() or not dialog.get_visible() or not current() or w.busy or not w.flush():
                return
            values = {}
            if editing:
                values = definition(objective.get_text(*objective.get_bounds(), False),
                                    criteria.get_text(*criteria.get_bounds(), False))
                if not values:
                    error.set_text(tr("Enter a goal and 1–8 distinct, short criteria.", "请填写目标和 1 至 8 条不重复的简短条件。"))
                    return
            if change == "confirm":
                values["checked"] = [v.get_active() for v in checks]
                if not checks or not all(values["checked"]):
                    return
            data = request(project, detail, change, values, binding, draft_id)
            if editing:
                self.apply(data, saving)
            else:
                dialog.close()
                self.apply(data)

        name = dict(edit=tr("Save","保存"), confirm=tr("Confirm completion", "确认达标")).get(change, self.names[change])
        accept = ui.button(name, submit, style="primary")
        footer.append(accept)
        if change == "confirm":
            accept.set_sensitive(False)
            for box in checks:
                box.connect("toggled", lambda *_: accept.set_sensitive(all(v.get_active() for v in checks)))

    def stop_from_row(self, row):
        w = self.w
        if not self.available() or w.busy or not row.get("canStop"):
            return

        def stop():
            detail = w.call(action="compose", mode="read", task=row["id"], projectID=row["projectID"])
            goal = detail.get("goal")
            if (not goal or goal["state"] != row["goalState"] or "stop" not in goal["actions"]
                    or any(detail[k] != row[k] for k in ("id", "run", "projectID", "thread", "metadata"))):
                return None
            return w.call(**request(row["projectID"], detail, "stop", {}, None, None))

        w.async_call(stop, lambda _: w.refresh())

    def apply(self, data, saving=None):
        w, tr = self.w, self.ui.tr
        w.busy = True
        w.generation += 1
        generation = w.generation
        w.render()
        w.input.set_editable(False)
        complete = saving() if saving else None

        def submit():
            try:
                return w.call(**data)
            except Reject as exc:
                return exc

        def finish(result):
            w.busy = False
            w.render()
            if generation != w.generation or w.page != "task" or w.project != data["projectID"]:
                return
            confirmed = (isinstance(result, dict) and result.get("projectID", False) == w.project
                         and bool(result.get("id")))
            if complete:
                if confirmed and data.get("change") == "edit":
                    confirmed = result["id"] == data["task"] and result.get("run") == data["run"]
                if not complete(confirmed, str(result) if isinstance(result, Reject) else None):
                    w.refresh()
                    return
            if confirmed:
                if result["id"] != w.task:
                    w.select(w.project, result["id"])
                    return
            else:
                w.banner.set_text(tr("Not confirmed. Check Task center.", "尚未确认，请查看任务中心。"))
            w.refresh()

        w.async_call(submit, finish)
