# SPDX-License-Identifier: MPL-2.0
"""Owner-only schedules from the current conversation inspector."""

from datetime import datetime, timedelta
import time

import conversation_mode as modes
import desktop_ops
import task_inspector
import task_schedule
from reading_panel import watch
from store import Store, uid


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


def show(w, ui, key):
    if not available(w, key) or key != task_inspector.owner(w) or not w.inspector.allowed():
        return
    tr, gtk = ui.tr, ui.gtk
    dialog, layout = w.modal(tr("Scheduled Tasks", "定时任务"), width=550, height=570)
    w.schedule_window = dialog
    dialog.connect("unrealize", lambda *_: setattr(w, "schedule_window", None))
    active = watch(w, ui, dialog, lambda: task_inspector.owner(w) == key)
    data = dict(action="task-schedule", projectID=key[0], task=key[1], run=key[2], thread=key[3])
    summary = ui.box(True, 8)
    layout.append(summary)
    actions = ui.box(spacing=6)
    layout.append(actions)
    notice = ui.label(tr("Loading…", "正在读取…"), "small", True)
    layout.append(notice)
    form = ui.box(True, 8)
    layout.append(form)
    current = None
    pending = False
    editing = False
    polling = None

    def error():
        nonlocal current
        current = None
        notice.set_text(tr("Unavailable or changed. Reopen to check.", "任务不可用或已变化，请重新打开核对。"))
        ui.clear(summary)
        ui.clear(actions)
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
        ui.clear(form)
        form.set_sensitive(True)
        notice.set_text("")
        form.append(ui.label(tr("Instructions for the next turn", "下一轮任务内容"), "section"))
        editor = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR, accepts_tab=False, top_margin=6, left_margin=6)
        editor.set_size_request(-1, 94)
        editor.update_property([gtk.AccessibleProperty.LABEL], [tr("Task instructions", "任务内容")])
        form.append(editor)
        form.append(ui.label(tr("Local time", "本机时间"), "section"))
        when = gtk.Entry(text=(datetime.now() + timedelta(minutes=5)).strftime("%Y-%m-%d %H:%M"), max_length=16)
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
        step.update_property([gtk.AccessibleProperty.LABEL], [tr("Hours", "小时")])
        unit = ui.label(tr("hours", "小时"))

        def changed(*_):
            step.set_visible(repeat.get_selected() == 1)
            unit.set_visible(step.get_visible())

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
            prompt = buf.get_text(*buf.get_bounds(), False).strip()
            if not prompt or len(prompt.encode()) > 16384 or desktop_ops._PRIVATE.search(prompt):
                notice.set_text(
                    tr("Enter a short instruction without credentials.", "请输入不含凭据的简短任务内容。")
                )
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
                return
            step.update()
            send(
                "create",
                due=due,
                text=prompt,
                hours=step.get_value_as_int() if repeat.get_selected() == 1 else 0,
                binding=current["binding"],
            )

        form.append(ui.button(tr("Schedule", "确认安排"), submit, "appointment-new", "primary"))
        editor.grab_focus()

    def render(value):
        nonlocal current
        current = value
        ui.clear(summary)
        ui.clear(actions)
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
                outcome = (
                    tr("Cancelled", "已取消")
                    if plan["outcome"] == "cancelled"
                    else tr(*PHASE.get(plan["outcome"], PHASE["review"]))
                )
                summary.append(
                    ui.label(
                        tr("Last run", "上次执行") + " · " + date(plan["last"]) + " · " + outcome, wrap=True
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
        if editing or pending or polling:
            return True
        token = polling = object()

        def finish(value):
            nonlocal polling, current
            if polling is not token:
                return
            polling = None
            if not active() or editing:
                return
            if not value:
                current = None
                error()
            elif current != value:
                render(value)

        w.async_call(lambda: w.call(**data, mode="list"), finish)
        return True

    refresh()
    ui.glib.timeout_add(1200, refresh)
