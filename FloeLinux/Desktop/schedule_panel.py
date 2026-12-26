# SPDX-License-Identifier: MPL-2.0
"""Owner-only schedules and local executor follow-ups."""

from datetime import datetime, timedelta
import re
import time

import conversation_mode as modes
import task_inspector
import task_schedule
import schedule_runs
from reading_panel import watch
from store import Reject, Store, uid


def available(w, key):
    if not (w.state or {}).get("taskSchedules"):
        return False
    try:
        store = Store(w.root)
        with store.tx(timeout=0.025) as db:
            t = task_inspector.current(store, db, key)
            if "webOrigin" in t or any(
                k in t for k in ("goal", "goalLocal", "source", "sourcePlan", "executionTask")
            ):
                return False
            if modes.mode(t) not in ("agent", "chat"):
                return False
            if db.execute(
                "SELECT 1 FROM sqlite_master WHERE name='task_schedules'"
            ).fetchone() and task_schedule.read(db, key[3]):
                return True
            # Only the host knows whether a temporary session credential is live.
            # It verifies the full binding again on list, creation and dispatch.
            return bool(
                task_schedule.ready(t)
                and w.state.get("setup") is False
                and t.get("modelBinding")
                and t["modelBinding"] == w.state.get("modelBinding")
            )
    except task_inspector.ERRORS:
        return False


def minute(value):
    """Only unambiguous local times. Repeating slots use elapsed hours."""
    local = datetime.strptime(value.strip(), "%Y-%m-%d %H:%M")
    candidates = {int(local.replace(fold=f).timestamp()) for f in (0, 1)}
    if len(candidates) != 1 or datetime.fromtimestamp(min(candidates)) != local:
        raise ValueError()
    return min(candidates)


def date(value):
    return datetime.fromtimestamp(value).astimezone().strftime("%Y-%m-%d %H:%M %Z")


def interval_hours(text):
    # Accept exact whole hours (including 12.0) without rounding a float.
    match = re.fullmatch(r"0*([0-9]{1,3})(?:\.0+)?", text)
    if match:
        hours = int(match[1])
        if 1 <= hours <= 168:
            return hours
    return None


PHASE = {
    "active": ("Scheduled", "已安排"),
    "paused": ("Paused", "已暂停"),
    "missed": ("Skipped · Service offline", "已跳过 · 服务离线"),
    "review": ("Needs review", "需核对"),
    "sent": ("Submitted", "已提交"),
    "cancelled": ("Schedule cancelled", "定时已取消"),
    "queued": ("Queued", "已排队"),
    "running": ("Running", "执行中"),
    "waiting": ("Waiting for your response", "等待你处理"),
    "cancelling": ("Stopping", "正在停止"),
    "completed": ("Completed", "已完成"),
    "failed": ("Failed", "失败"),
    "blocked": ("Blocked", "受阻"),
    "interrupted": ("Interrupted", "已中断"),
}


def show(w, ui, key, *, parent=None, current_owner=None):
    if parent is None:
        def current_owner():
            return task_inspector.owner(w) == key

        if not w.inspector.allowed():
            return
    if not current_owner() or not available(w, key):
        return
    tr, gtk = ui.tr, ui.gtk
    pages = gtk.Stack(hhomogeneous=False, vhomogeneous=False)
    layout = ui.margins(ui.box(True, 14), 22)
    pages.add_named(ui.scroll(layout), "schedule")
    dialog, _ = w.modal(tr("Scheduled Tasks", "定时任务"), parent=parent, panel=pages, width=550, height=570)
    w.schedule_window = dialog
    dialog.connect("unrealize", lambda *_: setattr(w, "schedule_window", None))
    active = watch(w, ui, dialog, current_owner)
    data = dict(action="task-schedule", projectID=key[0], task=key[1], run=key[2], thread=key[3])
    summary = ui.box(True, 8)
    layout.append(summary)
    actions = ui.box(spacing=6)
    layout.append(actions)
    notice = ui.label(tr("Loading…", "正在读取…"), "small", True)
    layout.append(notice)
    form = ui.box(True, 8)
    layout.append(form)
    recent = ui.box(True, 6)
    layout.append(recent)
    selected = None
    stale = False
    current = None
    pending = False
    editing = False
    polling = None

    def back():
        nonlocal selected, polling, stale
        if selected is None or not active():
            return
        selected = polling = None
        stale = False
        output.set_text("")
        pages.set_visible_child_name("schedule")
        refresh()

    detail = ui.margins(ui.box(True, 12), 22)
    bar = ui.box(spacing=10)
    bar.append(ui.button(tr("Back", "返回"), back, "go-previous", only=True))
    heading = ui.label("", "title", hexpand=True)
    bar.append(heading)
    detail.append(bar)
    output = ui.label("", "answer", True, selectable=True, valign=gtk.Align.START)
    body = ui.scroll(output)
    detail.append(body)
    pages.add_named(detail, "result")
    unavailable = tr("Run unavailable. Return to check the schedule.", "该轮已不可用，请返回核对安排。")

    def open_run(source, item):
        nonlocal selected, polling
        if not active() or source is not current or pending or editing or selected is not None:
            return
        polling = None
        selected = (source["revision"], item)
        heading.set_text(date(item.due) + " · " + outcome(item.phase))
        output.set_text(tr("Loading…", "正在读取…"))
        body.get_vadjustment().set_value(0)
        pages.set_visible_child_name("result")
        refresh()

    def outcome(phase):
        return (tr("Cancelled", "已取消") if phase == "cancelled"
                else tr(*PHASE.get(phase, PHASE["review"])))

    def records(value):
        ui.clear(recent)
        rows = value.get("runs")
        if rows is None:
            return
        recent.append(ui.label(tr("Recent Runs", "最近运行"), "section"))
        if not rows:
            recent.append(ui.label(unavailable, "small", True))
        for item in rows:
            line = ui.box(spacing=8)
            caption = date(item.due) + " · " + outcome(item.phase)
            line.append(ui.label(caption, wrap=True, hexpand=True))
            if item.phase not in schedule_runs.ACTIVE:
                name = tr("Open Task", "打开任务")
                button = ui.button(name, lambda row=item: open_run(value, row), "go-next")
                button.update_property([gtk.AccessibleProperty.LABEL], [name + " · " + caption])
                line.append(button)
            recent.append(line)

    def error():
        nonlocal current
        current = None
        notice.set_text(tr("Unavailable or changed. Reopen to check.", "任务不可用或已变化，请重新打开核对。"))
        ui.clear(summary)
        ui.clear(actions)
        ui.clear(recent)
        form.set_sensitive(False)

    def send(mode, **extra):
        nonlocal pending, polling
        if not active() or pending or not current:
            return
        polling = None
        request = dict(
            data, mode=mode, confirmed=True, revision=current["revision"], operationID=uid(), **extra
        )
        actions.set_sensitive(False)
        form.set_sensitive(False)
        pending = True

        def finish(reply):
            nonlocal pending, editing
            pending = False
            if not active():
                return
            if not reply:
                error()
                return
            editing = False
            ui.clear(form)
            render(reply)

        w.async_call(lambda: w.call(**request), finish)

    def create(expected):
        nonlocal editing
        if not active() or editing or current is not expected or not current["available"]:
            return
        editing = True
        ui.clear(summary)
        ui.clear(actions)
        ui.clear(recent)
        ui.clear(form)
        form.set_sensitive(True)
        notice.set_text("")
        form.append(ui.label(tr("Instructions for the next turn", "下一轮任务内容"), "section"))
        editor = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR, accepts_tab=False, top_margin=6, left_margin=6)
        editor.set_size_request(-1, 94)
        editor.update_property([gtk.AccessibleProperty.LABEL], [tr("Task instructions", "任务内容")])
        form.append(editor)
        form.append(ui.label(tr("Local time", "本机时间"), "section"))
        # A truncated paste can parse as a different valid minute.
        when = gtk.Entry(text=(datetime.now() + timedelta(minutes=5)).strftime("%Y-%m-%d %H:%M"))
        when.update_property([gtk.AccessibleProperty.LABEL], [tr("Local time", "本机时间")])
        form.append(when)

        def clear_warning(*_):
            if editing and current is expected and not pending:
                notice.set_text("")

        when.connect("changed", clear_warning)
        editor.get_buffer().connect("changed", clear_warning)
        row = ui.box(spacing=6)
        repeat = gtk.DropDown.new_from_strings([tr("Once", "仅一次"), tr("Repeat every", "重复间隔")])
        repeat.update_property([gtk.AccessibleProperty.LABEL], [tr("Frequency", "频率")])
        step = gtk.SpinButton.new_with_range(1, 168, 1)
        step.set_value(24)
        step.set_numeric(False)
        step.set_update_policy(gtk.SpinButtonUpdatePolicy.IF_VALID)
        step.update_property([gtk.AccessibleProperty.LABEL], [tr("Hours", "小时")])
        unit = ui.label(tr("hours", "小时"))
        interval_error = tr("Enter a whole number of hours from 1 to 168.", "请输入 1 到 168 之间的整数小时。")

        # GTK formats/clamps on focus loss and Return, before Schedule is clicked.
        # Keep invalid text editable instead of replacing it with the adjustment.
        step.connect("output", lambda spin: interval_hours(spin.get_text()) is None)

        def clear_interval_error(*_):
            if notice.get_text() == interval_error and (
                repeat.get_selected() != 1 or interval_hours(step.get_text()) is not None
            ):
                clear_warning()

        step.connect("changed", clear_interval_error)

        def changed(*_):
            step.set_visible(repeat.get_selected() == 1)
            unit.set_visible(step.get_visible())
            clear_interval_error()

        repeat.connect("notify::selected", changed)
        changed()
        for widget in (repeat, step, unit):
            row.append(widget)
        form.append(row)
        form.append(
            ui.label(
                tr(
                    "Runs in this conversation with its existing permissions. Missed times are skipped while the local service is offline.",
                    "在此会话按原权限执行。本机服务离线时跳过错过的时段。",
                ),
                "small",
                True,
            )
        )

        def submit():
            if not editing or current is not expected or not active() or not form.get_sensitive():
                return
            buf = editor.get_buffer()
            try:
                prompt = task_schedule.instruction(buf.get_text(*buf.get_bounds(), False).strip())
            except Reject:
                notice.set_text(
                    tr("Enter a short instruction without credentials or hidden characters.",
                       "请输入简短的任务内容，去掉凭据和隐藏字符。")
                )
                editor.grab_focus()
                return
            try:
                due = minute(when.get_text())
                if not time.time() < due <= time.time() + 366 * 86400:
                    raise ValueError()
            except (OSError, ValueError, OverflowError):
                notice.set_text(
                    tr(
                        "Choose a future local time within 366 days · YYYY-MM-DD HH:MM",
                        "请填写 366 天内的未来本机时间 · YYYY-MM-DD HH:MM",
                    )
                )
                when.grab_focus()
                return
            hours = interval_hours(step.get_text()) if repeat.get_selected() == 1 else 0
            if hours is None:
                notice.set_text(interval_error)
                step.grab_focus()
                return
            send(
                "create",
                due=due,
                text=prompt,
                hours=hours,
                binding=current["binding"],
            )

        form.append(ui.button(tr("Schedule", "确认安排"), submit, "appointment-new", "primary"))
        editor.grab_focus()

    def render(value):
        nonlocal current
        current = value
        ui.clear(summary)
        ui.clear(actions)
        records(value)
        notice.set_text("")
        actions.set_sensitive(True)
        def control(mode):
            if value is current and not editing:
                send(mode)

        plan = value["plan"]
        if not plan:
            summary.append(ui.label(tr("No scheduled tasks yet", "暂无定时任务"), "section"))
        else:
            state = plan["state"]
            summary.append(ui.label(tr(*PHASE[state]), "title", True))
            if plan["text"]:
                summary.append(ui.label(plan["text"], "answer", True))
            hours = plan["hours"]
            pattern = tr(f"Every {hours} h", f"每 {hours} 小时") if hours else tr("Once", "仅一次")
            summary.append(ui.label(pattern, "section"))
            if plan["due"]:
                label = tr("Next run", "下次执行") if state == "active" else tr("Scheduled time", "原定时间")
                summary.append(ui.label(label + " · " + date(plan["due"]), wrap=True))
            if plan["skipped"]:
                summary.append(ui.label(tr("Skipped", "已跳过") + " · " + date(plan["skipped"]), "small", True))
            if plan["last"]:
                summary.append(
                    ui.label(
                        tr("Last run", "上次执行") + " · " + date(plan["last"]) + " · " + outcome(plan["outcome"]), wrap=True
                    )
                )
            if state == "active":
                actions.append(ui.button(tr("Pause", "暂停"), lambda: control("pause"), "media-playback-pause"))
            elif plan["canResume"]:
                actions.append(ui.button(tr("Resume", "恢复"), lambda: control("resume"), "media-playback-start"))
            elif state in ("review", "paused"):
                notice.set_text(
                    tr(
                        "Check the time, latest turn, model and permissions before scheduling again.",
                        "请核对时间、最新轮次、模型与权限后重新安排。",
                    )
                )
            if state in task_schedule.LIVE:
                actions.append(
                    ui.button(tr("Cancel schedule", "取消定时"), lambda: control("cancel"), "window-close")
                )
                summary.append(
                    ui.label(
                        tr("Pausing or cancelling only affects future runs.", "暂停或取消只影响之后的安排。"),
                        "small",
                        True,
                    )
                )
                return
        if value["available"]:
            actions.append(ui.button(tr("New schedule", "新建定时任务"), lambda: create(value), "list-add", "primary"))

    def refresh():
        nonlocal polling
        if not active():
            return False
        if editing or pending or polling or stale:
            return True
        token = polling = object()
        target = selected

        def read():
            value = w.call(**data, mode="list")
            if (value.get("plan") or {}).get("last"):
                try:
                    if target:
                        if target[0] != value["revision"]:
                            return None
                        return schedule_runs.recent(w.root, key, *target)[1]
                    value["runs"] = schedule_runs.recent(w.root, key, value["revision"])[0]
                except task_schedule.ERRORS:
                    value["runs"] = []
            return None if target else value

        def finish(value):
            nonlocal polling, current, stale
            if polling is not token:
                return
            polling = None
            if not active() or editing:
                return
            if target:
                if value is None or not schedule_runs.unchanged(w.root, key, *target):
                    stale = True
                    output.set_text(unavailable)
                    return
                content = value or tr("No displayable reply", "无可显示的回复")
                if output.get_text() != content:
                    output.set_text(content)
                return
            if not value:
                current = None
                error()
            elif current != value:
                render(value)

        w.async_call(read, finish)
        return True

    refresh()
    ui.glib.timeout_add(1200, refresh)
    return dialog


def show_center(w, ui):
    """Open the original schedule dialog without replacing the current task or its draft."""
    tr = ui.tr
    origin = w.generation, w.center_scope, w.selection.scope

    def current():
        return (w.center and not w.temp and not w.selection.editing and not w.selection.applying
                and origin == (w.generation, w.center_scope, w.selection.scope)
                and (w.state or {}).get("taskSchedules"))

    if not current() or not w.inspector.allowed() or not w.flush(timeout=0.025):
        return
    dialog, layout = w.modal(tr("Scheduled Tasks", "定时任务"), width=570, height=580)
    active = watch(w, ui, dialog, current)
    notice = ui.label(tr("Loading…", "正在读取…"), "small", True)
    notice.connect("notify::label", lambda label, *_: label.set_visible(bool(label.get_text())))
    listing = ui.box(True, 10)
    layout.append(notice)
    layout.append(listing)
    offset = 0
    rendered = pending = None

    def names():
        labels = {p["id"]: w.project_name(p) for p in w.state["projects"]
                  if not w.center_scope or w.center_scope == p["id"]}
        if not w.center_scope and w.scope_available(w.state, None):
            labels[None] = tr("No project", "无项目")
        return labels

    def detail_closed(*_):
        if not active() or getattr(w, "schedule_window", None):
            return
        listing.set_sensitive(False)
        notice.set_text(tr("Updating…", "正在更新…"))
        refresh()

    def actionable(token):
        return (active() and token is rendered and listing.get_sensitive()
                and not getattr(w, "schedule_window", None))

    def choose(item, token, chat):
        nonlocal rendered, pending
        if not actionable(token) or w.busy:
            return
        if item.project not in names() or not schedule_runs.current_entry(w.root, item):
            pending = rendered = None
            notice.set_text(tr("Schedule changed. Check again.", "定时任务已变化，请重新核对。"))
            ui.clear(listing)
            refresh()
            return
        if chat:
            if not w.flush(timeout=0.025):
                return
            dialog.close()
            w.select(item.project, item.task, history=True)
            if w.page == "task" and (w.project, w.task) == (item.project, item.task):
                w.center_return = True
                w.header()
        else:
            key = item.project, item.task, item.run, item.thread, w.generation
            child = show(w, ui, key, parent=dialog,
                         current_owner=lambda: active() and w.scope_available(w.state, item.project))
            if child is not None:
                # A poll started before this detail opened can no longer update its parent.
                pending = None
                child.connect("unrealize", detail_closed)

    def turn(delta, token):
        nonlocal offset, pending, rendered
        if actionable(token):
            offset += delta * schedule_runs.LIMIT
            pending = rendered = None
            ui.clear(listing)
            refresh()

    def draw(rows, more, labels, token):
        ui.clear(listing)
        empty = (tr("No scheduled tasks on this page", "本页没有定时任务")
                 if more or offset else tr("No scheduled tasks yet", "暂无定时任务"))
        notice.set_text("" if rows else empty)
        for item in rows:
            card = ui.box(True, 4)
            card.add_css_class("card")
            row = ui.box(spacing=4)
            title = item.title or tr("Scheduled Task", "定时任务")
            details = ui.button(title, lambda r=item: choose(r, token, False), "appointment-new")
            details.set_hexpand(True)
            row.append(details)
            row.append(ui.button(tr("Open chat", "打开会话"), lambda r=item: choose(r, token, True), "go-next"))
            card.append(row)
            parts = [labels[item.project], tr(*PHASE[item.state])]
            if item.state == "active" and item.due:
                parts.append(tr("Next run", "下次执行") + " " + date(item.due))
            card.append(ui.label(" · ".join(parts), "small", True))
            if item.last:
                outcome = tr("Cancelled", "已取消") if item.outcome == "cancelled" else tr(*PHASE.get(item.outcome, PHASE["review"]))
                card.append(ui.label(tr("Last run", "上次执行") + " " + date(item.last) + " · " + outcome, "small", True))
            listing.append(card)
        nav = ui.box(spacing=6)
        if offset:
            nav.append(ui.button(tr("Previous", "上一页"), lambda: turn(-1, token), "go-previous"))
        if more:
            nav.append(ui.button(tr("Next", "下一页"), lambda: turn(1, token), "go-next"))
        listing.append(nav)

    def refresh():
        nonlocal pending
        if not active():
            return False
        if pending or getattr(w, "schedule_window", None):
            return True
        labels, page, request = names(), offset, object()
        pending = request

        def finish(value):
            nonlocal pending, rendered
            if pending is not request or not active():
                return
            pending = None
            if not value or labels != names():
                ui.clear(listing)
                rendered = None
                notice.set_text(tr("Schedules unavailable.", "暂时无法读取定时任务。"))
            elif (value, labels) != rendered:
                rendered = value, labels
                draw(*value, labels, rendered)
            elif not listing.get_sensitive():
                notice.set_text("")
            listing.set_sensitive(True)

        w.async_call(lambda: schedule_runs.schedules(w.root, labels, page), finish)
        return True

    refresh()
    ui.glib.timeout_add(1200, refresh)


def show_followups(w, ui):
    """Show authorized follow-up records without assuming a compatible running service."""
    tr = ui.tr
    owner = w.selection.follow_owner
    origin = w.generation, w.selection.scope, w.selection.follow_route

    def current():
        return (owner is not None and owner == w.selection.follow_owner and w.center
                and w.center_scope is None and not w.temp and not w.archived
                and not w.selection.editing and not w.selection.applying
                and origin == (w.generation, w.selection.scope, w.selection.follow_route)
                and w.selection.current_scope() == w.selection.scope
                and (w.state or {}).get("platform") == "linux")

    if not current() or not w.inspector.allowed() or not w.flush(timeout=0.025):
        return
    if schedule_runs.follow_owner(w) != owner:
        w.selection.tell(tr("Follow-ups unavailable. Refresh the task center.",
                            "暂时无法查看跟进，请刷新任务中心。"))
        return

    offset = 0
    rendered = pending = selected = ticket = anchor = None
    read_only = tr("View only. This computer’s follow-up service could not be verified.",
                   "仅可查看。暂时无法确认本机服务是否支持项目跟进。")
    stack = ui.gtk.Stack(hhomogeneous=False, vhomogeneous=False)
    listing, detail = ui.box(True, 10), ui.box(True, 10)
    notice = ui.label(tr("Loading…", "正在读取…"), "small", True)
    notice.connect("notify::label", lambda label, *_: label.set_visible(bool(label.get_text())))
    page = ui.margins(ui.box(True, 10), 16)
    page.append(ui.label(read_only, "small", True))
    warning = ui.label(tr("Follow-up changed or unavailable. Check the list again.",
                          "跟进已变化或不可用，请重新核对列表。"), "small", True, visible=False)
    page.append(warning)
    page.append(notice)
    page.append(ui.scroll(listing))
    stack.add_named(page, "list")
    stack.add_named(ui.margins(detail, 16), "detail")

    def escape():
        if selected is None:
            return True
        back()
        return False

    dialog, _ = w.modal(tr("Project Follow-ups", "项目跟进"), width=570, height=580,
                        panel=stack, can_escape=escape)
    active = watch(w, ui, dialog, current)
    dialog.connect("unrealize", lambda *_: ui.clear(detail))
    outcomes = {
        "draft": tr("Draft ready", "已生成草稿"),
        "failed": tr("Check failed", "检查失败"),
        "empty": tr("No documents found", "未找到文档"),
        "unchanged": tr("No changes", "暂无变化"),
    }
    states = {"active": tr("Enabled", "已启用"), "paused": tr("Paused", "已暂停"),
              "stopped": tr("Stopped", "已停止")}

    def summary(item):
        kind = tr("Quote", "报价") if item.kind == "quote" else tr("Project brief", "项目简报")
        interval = tr("Once", "单次") if item.once else tr("Daily", "每天")
        folder = tr("Project root", "项目根目录") if item.folder == "." else item.folder
        source = tr("Device", "设备") + " " + item.peer[-8:] + " · " + tr("Project", "项目") + " " + item.project[-8:]
        lines = [folder, " · ".join((kind, interval, states[item.state])), source]
        if item.due:
            lines.append(tr("Scheduled time", "计划时间") + " " + date(item.due))
        if item.outcome:
            lines.append(tr("Last check", "上次检查") + " · " + outcomes[item.outcome])
        return "\n".join(lines)

    def back(error=False):
        nonlocal selected, ticket, pending, rendered, anchor
        selected = ticket = pending = None
        ui.clear(detail)
        listing.set_sensitive(False)
        listing.set_opacity(0)
        if error:
            rendered = anchor = None
            ui.clear(listing)
            warning.set_visible(True)
        stack.set_visible_child_name("list")
        refresh()

    def choose(item, token, button):
        nonlocal pending, selected, ticket, anchor
        if (not active() or w.busy or selected is not None or token is not rendered
                or not listing.get_sensitive() or button.get_root() != dialog):
            return
        pending = None
        try:
            row, reports = schedule_runs.follow_detail(w, owner, item)
        except task_schedule.ERRORS:
            back(error=True)
            return
        if not active():
            dialog.close()
            return
        selected, anchor = row, (item, button)
        warning.set_visible(False)
        ticket = key = object()
        ui.clear(detail)
        head = ui.box(spacing=8)
        previous = ui.button(tr("Back", "返回"), lambda: back() if active() and key is ticket else None,
                             "go-previous")
        head.append(previous)
        head.append(ui.label(row.name, "title", hexpand=True))
        detail.append(head)
        detail.append(ui.label(read_only, "small", True))
        content = ui.box(True, 10)
        content.append(ui.label(row.name + "\n" + summary(row), "small", True))
        content.append(ui.label(tr("Drafts are for review only. Nothing is sent automatically.",
                                   "草稿仅供查看，不会自动发送。"), "small", True))
        if not reports:
            content.append(ui.label(tr("No checks yet", "暂无检查记录"), "small"))
        for at, outcome, draft in reports:
            content.append(ui.label(date(at) + " · " + outcomes[outcome], "section", True))
            if draft is not None:
                content.append(ui.label(draft or tr("Draft hidden for privacy.", "已隐藏敏感草稿。"), wrap=True))
        detail.append(ui.scroll(content))
        stack.set_visible_child_name("detail")
        previous.grab_focus()

    def turn(delta, token):
        nonlocal offset, pending, rendered
        if active() and selected is None and token is rendered and listing.get_sensitive():
            offset += delta * schedule_runs.LIMIT
            warning.set_visible(False)
            pending = rendered = None
            ui.clear(listing)
            refresh()

    def draw(rows, more, token):
        nonlocal anchor
        ui.clear(listing)
        for item in rows:
            card = ui.box(True, 4)
            card.add_css_class("card")
            button = ui.button(item.name, None, "folder")
            if anchor and item.same_plan(anchor[0]):
                anchor = item, button
            button.connect("clicked", lambda b, r=item: choose(r, token, b))
            card.append(button)
            card.append(ui.label(summary(item), "small", True))
            listing.append(card)
        nav = ui.box(spacing=6)
        if offset:
            nav.append(ui.button(tr("Previous", "上一页"), lambda: turn(-1, token), "go-previous"))
        if more:
            nav.append(ui.button(tr("Next", "下一页"), lambda: turn(1, token), "go-next"))
        listing.append(nav)

    def refresh():
        nonlocal pending
        if not active():
            return False
        if selected is not None:
            try:
                schedule_runs.follow_detail(w, owner, selected)
            except task_schedule.ERRORS:
                back(error=True)
            return True
        if pending is not None:
            return True
        pending = request = object()
        start = offset

        def finish(value):
            nonlocal pending, rendered, anchor
            if pending is not request or not active() or selected is not None:
                return
            pending = None
            if value is None or schedule_runs.follow_owner(w) != owner:
                rendered = anchor = None
                ui.clear(listing)
                notice.set_text(tr("Follow-ups unavailable.", "暂时无法读取项目跟进。"))
                return
            listing.set_sensitive(True)
            listing.set_opacity(1)
            if value != rendered:
                rendered = value
                draw(*value, rendered)
            if anchor and anchor[1].get_root() == dialog:
                anchor[1].grab_focus()
            anchor = None
            notice.set_text("" if value[0] else tr("No available follow-ups on this page.", "本页暂无可查看的跟进。"))

        w.async_call(lambda: schedule_runs.follow_page(w, owner, start), finish)
        return True

    refresh()
    ui.glib.timeout_add(1200, refresh)
