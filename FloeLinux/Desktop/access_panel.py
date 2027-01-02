# SPDX-License-Identifier: MPL-2.0
"""GTK owner prompts. Secrets never travel via the task transport."""
import contextlib
import threading
import time

import task_access as access
from desktop_ops import binding
from store import Store, check
from workbench import get_task


def fingerprint(cancelled):
    from gi.repository import Gio, GLib
    bus = "net.reactivated.Fprint"
    manager = "/net/reactivated/Fprint/Manager"
    context = GLib.MainContext.new()
    context.push_thread_default()
    connection = None
    try:
        # Use a dedicated connection so a different window cannot share this claim.
        connection = Gio.DBusConnection.new_for_address_sync(
            Gio.dbus_address_get_for_bus_sync(Gio.BusType.SYSTEM, None),
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None)

        def call(service, path, interface, method, value=None):
            args = GLib.Variant("(s)", (value,)) if value is not None else None
            return connection.call_sync(service, path, interface, method, args, None,
                                        Gio.DBusCallFlags.NONE, 3500, None).unpack()

        device, = call(bus, manager, bus+".Manager", "GetDefaultDevice")
        owner, = call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                      "GetNameOwner", bus)

        def invoke(method, value=None):
            return call(owner, device, bus+".Device", method, value)

        results = []

        def status(_conn, sender, path, _interface, _signal, params):
            result, done = params.unpack()
            if sender == owner and path == device and done:
                results.append(result == "verify-match")

        if cancelled.is_set():
            return False
        invoke("Claim", "")
        try:
            subscription = connection.signal_subscribe(owner, bus+".Device", "VerifyStatus", device,
                                                       None, Gio.DBusSignalFlags.NONE, status)
            try:
                invoke("VerifyStart", "any")
                deadline = time.monotonic()+25
                while not results and time.monotonic() < deadline and not cancelled.wait(0.05):
                    context.iteration(False)
                return results == [True] and not cancelled.is_set()
            finally:
                connection.signal_unsubscribe(subscription)
                with contextlib.suppress(GLib.Error):
                    invoke("VerifyStop")
        finally:
            with contextlib.suppress(GLib.Error):
                invoke("Release")
    except GLib.Error:
        return False
    finally:
        if connection:
            with contextlib.suppress(GLib.Error):
                connection.close_sync(None)
        context.pop_thread_default()


def ask(window, ui, parent, store, expected, done, *, change=None):
    tr, gtk = ui.tr, ui.gtk
    title = (tr("Enable Full Access?", "开启完全访问？") if change is None else
             tr("Change verification?", "更改验证方式？"))
    dialog, body = window.modal(title, parent, width=460, height=410)
    cancelled = threading.Event()
    dialog.connect("unrealize", lambda *_: cancelled.set())
    if change is None:
        body.append(ui.label(tr("Skip prompts for listing project folders and supported read-only commands in this task. "
                                "File changes still require approval.",
                                "仅此任务免审查看项目子目录和执行支持的只读命令。修改文件仍需逐次确认。"), wrap=True))
    elif change == "confirm":
        body.append(ui.label(tr("Future tasks will require confirmation only.", "此后开启时只需二次确认。"), wrap=True))

    def field(name):
        body.append(ui.label(name))
        entry = gtk.PasswordEntry()
        entry.update_property([gtk.AccessibleProperty.LABEL], [name])
        body.append(entry)
        dialog.connect("unrealize", lambda *_: entry.set_text(""))
        return entry

    current = field(tr("Current secondary password", "当前二级密码")) if expected["method"] == "password" else None
    new = repeat = None
    if change == "password":
        new = field(tr("New secondary password (8–256 characters)", "新二级密码（8 至 256 个字符）"))
        repeat = field(tr("Repeat password", "再次输入密码"))
    scan = "fingerprint" in (expected["method"], change)
    if scan:
        body.append(ui.label(tr("After confirming, touch the reader with an enrolled finger.",
                                "确认后，请用系统已录入的手指触碰指纹传感器。"), wrap=True))
    status = ui.label("", wrap=True)
    body.append(status)
    actions = ui.box(spacing=8)
    body.append(actions)
    actions.append(ui.button(tr("Cancel", "取消"), dialog.close))

    def submit():
        if not confirm.get_sensitive():
            return
        secret = current.get_text() if current else ""
        value = new.get_text() if new else ""
        if new and (not 8 <= len(value) <= 256 or not value.strip() or repeat.get_text() != value):
            status.set_text(tr("Check password length and both entries.", "请检查长度和两次输入是否一致。"))
            return
        for entry in (current, new, repeat):
            if entry:
                entry.set_text("")
        confirm.set_sensitive(False)
        status.set_text(tr("Touch the fingerprint reader.", "请触碰指纹传感器。") if scan else
                        tr("Checking…", "正在验证…"))

        def finish(ok):
            if cancelled.is_set() or not dialog.get_visible():
                return
            if ok:
                dialog.close()
                done()
            else:
                status.set_text(tr("Verification failed. Check your credentials or device and retry shortly.",
                                   "验证未通过，请检查密码或指纹设备，稍后重试。"))
                confirm.set_sensitive(True)

        window.async_call(lambda: access.authorize(store, expected, secret, fingerprint, cancelled,
                                                   change=change, new_password=value), finish)

    confirm = ui.button(tr("Enable for this task", "仅对此任务开启") if change is None
                        else tr("Confirm change", "确认更改"), submit, style="primary")
    actions.append(confirm)


def settings(window, ui, parent):
    tr = ui.tr
    dialog, body = window.modal(tr("Full Access verification", "完全访问验证"), parent, width=450, height=380)
    status = ui.label(tr("Choose how to verify before enabling Full Access for a task.",
                         "选择为任务开启完全访问时的验证方式。"), wrap=True)
    body.append(status)

    def load():
        store = Store(window.root)
        with store.tx() as db:
            return store, access.guard(db)

    def ready(pair):
        if not dialog.get_visible():
            return
        if not pair:
            status.set_text(tr("Storage unavailable.", "本机存储不可用。"))
            return
        store, expected = pair

        def saved():
            dialog.close()
            settings(window, ui, parent)

        choices = [("confirm", tr("Confirmation only", "二次确认")),
                   ("password", tr("Secondary password", "二级密码")),
                   ("fingerprint", tr("System fingerprint", "系统指纹"))]
        for key, name in choices:
            selected = expected["method"] == key
            if selected and key == "password":
                name = tr("Change secondary password", "更改二级密码")
            button = ui.button(name, lambda k=key: ask(window, ui, dialog, store, expected, saved, change=k),
                               "object-select" if selected else None)
            button.set_sensitive(not selected or key == "password")
            body.append(button)
        body.append(ui.label(tr("Fingerprint requires fprintd and an enrolled finger. Changing verification "
                                "requires your current method. Existing task choices stay in effect.",
                                "指纹需安装 fprintd 并在系统录入。更改时需通过当前验证，已开启的任务保持原设置。"),
                             "small", True))
    window.async_call(load, ready)


def scope(window):
    return window.generation, window.project, window.task, (window.state or {}).get("modelBinding")


def ticket(window):
    old, value = getattr(window, "access_ticket", (None, None))
    return value if value and old == scope(window) and window.current_task_mode() == "agent" else None


def mount(window, ui, dialog, items):
    tr = ui.tr
    origin = scope(window)
    _, project, task, model = origin
    status = ui.label("", wrap=True)
    items.append(status)
    if not window.state.get("taskAccess"):
        status.set_text(tr("Update and restart the device service.", "请更新并重启设备服务。"))
        return
    available = window.state.get("readOnlyCommands") is True

    def current():
        return (dialog.get_visible() and origin == scope(window) and not window.busy
                and window.current_task_mode() == "agent")

    def load():
        store = Store(window.root)
        with store.tx() as db:
            guard = access.guard(db)
            grant = binding(store, db, project)
            check(grant["files"])
            if task:
                t = get_task(store, db, task)
                check(access.eligible(t, grant))
                import document_review
                import models
                cfg = document_review.override(db, t, models.current(db))
                return store, guard, access.revision(db, t, grant), cfg
            return store, guard, None, {}

    def loaded(result):
        if not current():
            return
        if not result:
            status.set_text(tr("Full Access is unavailable for this task.", "此任务不支持完全访问。"))
            return
        store, guard, previous, cfg = result
        pending = ticket(window)
        active = bool(previous or pending)
        prompt = tr("Full Access skips confirmation for listing project subfolders. ",
                    "完全访问可免审查看项目子目录。")
        prompt += (tr("It also allows limited pwd, ls, cat and wc on a project copy.",
                      "还可在项目副本上使用受限的 pwd、ls、cat 和 wc。") if available else
                   tr("Commands are off because bubblewrap is unavailable.", "当前无法使用 bubblewrap，命令执行已关闭。"))
        status.set_text(prompt)

        def apply():
            if not current():
                return
            control.set_sensitive(False)

            def write():
                with store.tx() as db:
                    grant = binding(store, db, project)
                    if not active:
                        check(access.guard(db) == guard)
                    if task:
                        access.set_task(db, get_task(store, db, task), grant, previous, not active)
                    elif not active:
                        return access.draft(db, grant, model)
                    else:
                        access.discard(db, pending)
                    return True

            def saved(value):
                if not current():
                    return
                if not value:
                    status.set_text(tr("Could not save. Reopen Permissions.", "未能保存，请重新打开权限。"))
                    return
                if not task:
                    window.access_ticket = (origin, None if active else value)
                    window.render()
                dialog.close()
                window.refresh(invalidate=True)
                window.banner.set_text(tr("Full Access off", "完全访问已关闭") if active else
                                       tr("Full Access on for this task", "此任务已开启完全访问"))
            window.async_call(write, saved)

        def toggle():
            if current():
                if active:
                    apply()
                else:
                    ask(window, ui, dialog, store, guard, apply)

        control = ui.button(tr("Turn off Full Access", "关闭完全访问") if active else
                            tr("Enable Full Access…", "开启完全访问…"), toggle, "security-high")
        items.append(control)
        if task and cfg.get("selectedModels") and cfg["binding"] == model:
            import document_review
            import models
            choices = [""] + cfg["selectedModels"]
            picker = ui.gtk.DropDown.new_from_strings([tr("Manual review", "人工审批")] + choices[1:])
            picker.set_selected(choices.index(cfg.get("reviewer", "")))
            thinking = ui.gtk.CheckButton(label=tr("Reviewer reasoning", "审批模型思考"), active=cfg.get("thinking", False))
            items.append(ui.label(tr("Optional document review for this task. You confirm all writes.",
                                     "可为此任务选择文档审批模型，写入仍需你确认。"), wrap=True))
            items.append(picker)
            items.append(thinking)
            def update():
                if not current():
                    return
                change = dict(reviewer=choices[picker.get_selected()], thinking=thinking.get_active())
                with contextlib.suppress(Exception):
                    with store.tx(timeout=0.1) as db:
                        live = get_task(store, db, task)
                        check(access.eligible(live, binding(store, db, project)))
                        check(models.current(db).get("revision") == cfg["revision"])
                        document_review.override(db, live, cfg, change)
                    dialog.close()
                    return
                status.set_text(tr("Open Permissions again.", "请重新打开权限。"))
            items.append(ui.button(tr("Save reviewer", "保存审批设置"), update))
        items.append(ui.button(tr("Verification method", "验证方式"), lambda: settings(window, ui, dialog)))

    window.async_call(load, loaded)
