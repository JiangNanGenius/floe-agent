#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native GTK application. The only task transport is the owner's Unix socket."""

import argparse
import os
import resource
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "Device"))
from host import query
from store import Store, uid
from workbench import LOCAL


def main():
    p = argparse.ArgumentParser(prog="floe-linux desktop")
    p.add_argument("--state-root", type=Path, default=Path.home() / ".local/state/floe-linux")
    p.add_argument("--language", choices=["en", "zh"])
    p.add_argument("--theme", choices=["light", "dark"])
    args = p.parse_args()
    if not os.geteuid():
        sys.exit("Run as your regular user / 请使用普通用户运行")
    try:
        import gi

        gi.require_version("Gtk", "4.0")
        gi.require_version("Gdk", "4.0")
        from gi.repository import Gdk, Gio, GLib, Gtk, Pango
    except (ImportError, ValueError):
        sys.exit("Install python3-gi and gir1.2-gtk-4.0 / 请安装 GTK 4 与 Python 绑定")
    global gtk, gdk, glib, pango, gio, zh
    gtk, gdk, glib, pango, gio = Gtk, Gdk, GLib, Pango, Gio
    zh = (args.language or GLib.get_language_names()[0]).lower().startswith("zh")
    app = Gtk.Application(application_id="org.floeagent.Workbench", flags=Gio.ApplicationFlags.NON_UNIQUE)

    def start(app):
        global ui
        ui = Window(app, args)

    app.connect("activate", start)
    return app.run([])


def tr(en, cn):
    return cn if zh else en


def box(vertical=False, spacing=0, **opts):
    return gtk.Box(
        orientation=gtk.Orientation.VERTICAL if vertical else gtk.Orientation.HORIZONTAL, spacing=spacing, **opts
    )


def label(value="", style="", wrap=False, **opts):
    l = gtk.Label(label=value, xalign=0, wrap=wrap, **opts)
    if wrap:
        l.set_wrap_mode(pango.WrapMode.WORD_CHAR)
    else:
        l.set_ellipsize(pango.EllipsizeMode.END)
    if style:
        l.add_css_class(style)
    return l


def button(title, fn, icon=None, style=None, only=False):
    b = gtk.Button(hexpand=False)
    row = box(spacing=9)
    if icon == "gear":
        row.append(gtk.Image.new_from_file(str(HERE / "settings-symbolic.svg")))
    elif icon:
        row.append(gtk.Image.new_from_icon_name(icon + "-symbolic"))
    if not only:
        row.append(label(title, hexpand=True))
    b.set_child(row)
    b.set_tooltip_text(title)
    b.update_property([gtk.AccessibleProperty.LABEL], [title])
    b.connect("clicked", lambda *_: fn())
    if style:
        b.add_css_class(style)
    return b


def clear(row):
    root = row.get_root()
    focus = root.get_focus() if root else None
    if focus and focus.is_ancestor(row):
        root.set_focus(None)
    while row.get_first_child():
        row.remove(row.get_first_child())


def margins(widget, n):
    for k in ("top", "bottom", "start", "end"):
        getattr(widget, "set_margin_" + k)(n)
    return widget


def scroll(child):
    s = gtk.ScrolledWindow(vexpand=True, child=child)
    s.set_policy(gtk.PolicyType.NEVER, gtk.PolicyType.AUTOMATIC)
    return s


def titlebar(window, row, main=False):
    # WindowHandle delegates only move, resize and double click to the compositor.
    # All controls and their artwork are owned by the workbench.
    controls = box(spacing=5)
    if main:
        controls.add_css_class("main-actions")
    controls.add_css_class("window-actions")

    def glyph(name):
        icon = gtk.Image.new_from_file(str(HERE / (name + "-symbolic.svg")))
        icon.set_halign(gtk.Align.CENTER)
        icon.set_valign(gtk.Align.CENTER)
        icon.set_pixel_size(16)
        return icon

    def action(name, caption, callback):
        b = gtk.Button(valign=gtk.Align.CENTER, hexpand=False)
        b.add_css_class("win-action")
        b.add_css_class(name)
        b.set_tooltip_text(caption)
        b.update_property([gtk.AccessibleProperty.LABEL], [caption])
        b.set_child(glyph(name))
        b.connect("clicked", lambda *_: callback())
        controls.append(b)
        return b

    if main:
        action("minimize", tr("Minimize", "最小化"), window.minimize)
        zoom = action(
            "maximize",
            tr("Maximize", "最大化"),
            lambda: window.unmaximize() if window.is_maximized() else window.maximize(),
        )

        def sync(*_):
            enlarged = window.is_maximized()
            name = "restore" if enlarged else "maximize"
            caption = tr("Restore", "还原") if enlarged else tr("Maximize", "最大化")
            zoom.set_child(glyph(name))
            zoom.set_tooltip_text(caption)
            zoom.update_property([gtk.AccessibleProperty.LABEL], [caption])

        window.connect("notify::maximized", sync)
    action("close", tr("Close", "关闭"), window.close)
    row.append(controls)
    handle = gtk.WindowHandle()
    handle.set_child(row)
    window.set_titlebar(handle)


class Window:
    def __init__(self, app, args):
        self.root = args.state_root
        self.pool = ThreadPoolExecutor(max_workers=2)
        self.win = gtk.ApplicationWindow(
            application=app, title="Floe Agent", default_width=1180, default_height=800
        )
        self.win.add_css_class("floe")
        self.win.set_size_request(640, 470)
        app.set_accels_for_action("win.settings", ["<Primary>comma"])
        settings = gio.SimpleAction.new("settings", None)
        settings.connect("activate", lambda *_: self.settings())
        self.win.add_action(settings)
        self.win.connect("close-request", self.close)
        self.closed = False
        self.project = self.task = self.state = self.snapshot = self.busy = None
        self.loading = False
        self.dark = (
            args.theme == "dark"
            if args.theme
            else gtk.Settings.get_default().get_property("gtk-application-prefer-dark-theme")
        )
        self.css = gtk.CssProvider()
        gtk.StyleContext.add_provider_for_display(gdk.Display.get_default(), self.css, 800)
        self.theme()
        shell = box()
        self.win.set_child(shell)
        self.rail = box(True, width_request=220, hexpand=False)
        self.rail.add_css_class("rail")
        shell.append(self.rail)
        frame = box()
        head = box(height_request=52, width_request=220, hexpand=False)
        self.rail_head = head
        head.set_css_classes(["rail-head"])
        head.append(label("Floe Agent", "title", hexpand=True, margin_start=10))
        head.append(button(tr("Search", "搜索"), self.search_toggle, "system-search", only=True))
        head.append(button(tr("Hide sidebar", "收起侧栏"), self.toggle, "sidebar-show", only=True))
        frame.append(head)
        self.search = gtk.SearchEntry(visible=False)
        self.search.connect("search-changed", lambda *_: self.sidebar())
        self.rail.append(self.search)
        self.new = button(tr("New task", "新建任务"), lambda: self.select(self.project), "document-new")
        self.rail.append(self.new)
        self.nav = box(True)
        self.rail.append(scroll(self.nav))
        gear = button(tr("Settings", "设置"), self.settings, "gear", only=True)
        gear.set_halign(gtk.Align.START)
        gear.set_size_request(44, 44)
        self.rail.append(gear)

        main = box(True, hexpand=True)
        shell.append(main)
        bar = box(spacing=5)
        bar.add_css_class("toolbar")
        self.show_panel = button(tr("Show sidebar", "展开侧栏"), self.toggle, "sidebar-show", only=True)
        self.show_panel.set_visible(False)
        bar.append(self.show_panel)
        self.title = label("", "title", hexpand=True, margin_start=6)
        bar.append(self.title)
        bar.append(button(tr("Pending requests", "待处理请求"), self.review, "dialog-question", only=True))
        bar.append(button(tr("Projects", "工作区"), self.show_projects, "folder", only=True))
        bar.set_hexpand(True)
        frame.append(bar)
        titlebar(self.win, frame, True)
        self.body = box(True, vexpand=True, margin_bottom=14)
        main.append(self.body)

        def resize(*_):
            pad = max(16, (main.get_width() - 800) // 2)
            if self.body.get_margin_start() != pad:
                self.body.set_margin_start(pad)
                self.body.set_margin_end(pad)
            return True

        main.add_tick_callback(resize)
        self.empty = box(True, 12, valign=gtk.Align.CENTER, halign=gtk.Align.CENTER, vexpand=True)
        logo = gtk.Image.new_from_file(str(HERE.parent / "public/brand.png"))
        logo.set_pixel_size(52)
        self.empty.append(logo)
        self.empty.append(label(tr("What should Floe do today?", "今天想让 Floe 完成什么？"), "title"))
        self.body.append(self.empty)
        thread = box(True, 20, margin_top=24, margin_bottom=24)
        self.feed = scroll(thread)
        self.body.append(self.feed)
        self.prompt = label("", "pill", True, halign=gtk.Align.END, selectable=True)
        self.answer = label("", "answer", True, selectable=True)
        self.phase = label("", "small")
        for w in (self.prompt, self.answer, self.phase):
            thread.append(w)
        self.actions = box(spacing=8)
        thread.append(self.actions)
        self.banner = label("", "small", True, margin_bottom=10)
        self.body.append(self.banner)
        self.composer = box(True, 5)
        self.composer.add_css_class("compose")
        top = box(spacing=6)
        self.input = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR, top_margin=4, left_margin=5, right_margin=5)
        self.buf = self.input.get_buffer()
        self.buf.connect("changed", self.enable)
        holder = gtk.ScrolledWindow(
            child=self.input,
            hexpand=True,
            min_content_height=46,
            max_content_height=145,
            propagate_natural_height=True,
        )
        self.hint = label(
            tr("Describe a task for Floe", "描述你想让 Floe 完成的任务"),
            "small",
            halign=gtk.Align.START,
            valign=gtk.Align.START,
            margin_start=6,
            margin_top=6,
        )
        self.hint.set_can_target(False)
        overlay = gtk.Overlay(hexpand=True)
        overlay.set_child(holder)
        overlay.add_overlay(self.hint)
        top.append(overlay)
        self.send = button(tr("Send", "发送"), self.submit, "go-up", "primary", True)
        self.send.set_valign(gtk.Align.START)
        top.append(self.send)
        self.composer.append(top)
        bottom = box(spacing=8)
        bottom.append(gtk.Image.new_from_icon_name("folder-symbolic"))
        self.scope = label("", "small", hexpand=True)
        bottom.append(self.scope)
        self.input.set_tooltip_text(tr("Enter to send · Shift+Enter for a new line", "回车发送 · Shift+回车换行"))
        self.composer.append(bottom)
        self.body.append(self.composer)
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.input.add_controller(keys)
        self.render()
        self.win.present()
        self.refresh()
        glib.timeout_add(1000, self.refresh)

    def theme(self):
        gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", self.dark)
        colors = {
            "canvas": ("ffffff", "1e1e20"),
            "ink": ("192339", "f0f2f8"),
            "muted": ("56677e", "b4bdca"),
            "line": ("dee3ea", "3e4249"),
            "sidebar": ("f5f6f8", "27282c"),
            "hover": ("e4efff", "26446a"),
            "accent": ("1768da", "77b1ff"),
        }
        source = (
            "".join(f"@define-color {k} #{v[self.dark]};\n" for k, v in colors.items())
            + (HERE / "floe.css").read_text()
        )
        self.css.load_from_data(source.encode())

    def close(self, *_):
        self.closed = True
        self.pool.shutdown(wait=False, cancel_futures=True)
        return False

    def call(self, **args):
        return query(Store(self.root), **args)

    def async_call(self, work, done):
        def finish(f):
            if not self.closed:
                done(None if f.cancelled() or f.exception() else f.result())
            return False

        self.pool.submit(work).add_done_callback(lambda f: glib.idle_add(finish, f))

    def api(self, path, data=None):
        return self.call(action="ui", method="POST" if data is not None else "GET", path=path, body=data or {})

    def refresh(self):
        if self.closed:
            return False
        if self.loading:
            return True
        self.loading = True
        target = self.task

        def read():
            state = self.api("/api/state")
            detail = (
                self.api("/api/tasks/" + target)
                if target and any(t["id"] == target for t in state["tasks"])
                else None
            )
            return state, detail

        def finish(value):
            self.loading = False
            if self.task != target:
                self.refresh()
                return
            if value:
                state, detail = value
                if self.state == state and self.snapshot == detail:
                    return
                self.state, self.snapshot = state, detail
                projects = state["projects"]
                if not any(p["id"] == self.project for p in projects):
                    self.project = projects[0]["id"] if len(projects) == 1 else None
                    self.buf.set_text("")
                if detail is None:
                    self.task = None
            else:
                self.state = self.snapshot = self.task = self.project = None
            self.sidebar()
            self.render()

        self.async_call(read, finish)
        return True

    def key(self, _event, key, _code, mods):
        if key in (gdk.KEY_Return, gdk.KEY_KP_Enter) and not mods & gdk.ModifierType.SHIFT_MASK:
            if self.send.get_sensitive():
                self.submit()
            return True
        return False

    def enable(self, *_):
        self.hint.set_visible(self.buf.get_char_count() == 0)
        self.send.set_sensitive(
            bool(
                self.project
                and self.state
                and not self.busy
                and self.buf.get_text(*self.buf.get_bounds(), False).strip()
            )
        )

    def toggle(self):
        self.rail.set_visible(not self.rail.get_visible())
        self.rail_head.set_visible(self.rail.get_visible())
        self.show_panel.set_visible(not self.rail.get_visible())

    def show_projects(self):
        if not self.rail.get_visible():
            self.toggle()
        self.search.set_text("")
        self.search.set_visible(True)
        self.search.grab_focus()

    def search_toggle(self):
        on = not self.search.get_visible()
        self.search.set_visible(on)
        if on:
            self.search.grab_focus()
        else:
            self.search.set_text("")

    def sidebar(self):
        clear(self.nav)
        self.new.remove_css_class("active")
        if not self.task:
            self.new.add_css_class("active")
        q = self.search.get_text().casefold()
        state = self.state or dict(projects=[], tasks=[])
        for title, rows in (
            (tr("Projects", "工作区"), state["projects"]),
            (tr("Recent tasks", "最近任务"), state["tasks"]),
        ):
            self.nav.append(label(title, "section"))
            for row in rows:
                task = row.get("projectID")
                name = row.get("title") or row.get("name")
                if q not in name.casefold() or task and task != self.project:
                    continue
                active = row["id"] == (self.task if task else self.project)
                self.nav.append(
                    button(
                        name,
                        lambda r=row: self.select(
                            r.get("projectID", r["id"]), r["id"] if "projectID" in r else None
                        ),
                        None if task else "folder",
                        "selected" if active else None,
                    )
                )

    def select(self, project, task=None):
        if self.busy:
            return
        if self.project != project or task:
            self.buf.set_text("")
        self.project, self.task, self.snapshot = project, task, None
        self.sidebar()
        self.render()
        if not task:
            self.input.grab_focus()
        self.refresh()

    def render(self):
        t = self.snapshot
        self.empty.set_visible(not self.task)
        self.feed.set_visible(bool(self.task))
        self.composer.set_visible(not self.task)
        self.title.set_text(t["title"] if t else tr("New task", "新建任务"))
        self.prompt.set_text(t["prompt"] if t else "")
        self.answer.set_text(t["answer"] if t else "")
        self.phase.set_text("")
        self.banner.set_text(
            self.state.get("notice", "")
            if self.state
            else tr("Service offline. Start Device Link on this computer.", "服务未连接，请在本机启动设备服务。")
        )
        clear(self.actions)
        if t:
            status = t["status"]
            names = dict(
                queued="排队中",
                running="执行中",
                waiting="等待处理",
                completed="已完成",
                failed="失败",
                interrupted="已中断",
                cancelled="已取消",
            )
            self.phase.set_text(names[status] if zh else status.capitalize())
            if status == "waiting":
                self.actions.append(
                    button(tr("Review request", "处理请求"), self.review, "dialog-question", "primary")
                )
            if t["canStop"]:
                self.actions.append(button(tr("Stop", "停止"), self.stop, "media-playback-stop"))
            if t["answer"]:
                self.actions.append(
                    button(tr("Copy", "复制"), lambda: self.win.get_clipboard().set(t["answer"]), "edit-copy")
                )
        name = next((p["name"] for p in (self.state or {}).get("projects", []) if p["id"] == self.project), None)
        self.scope.set_text(name or tr("Choose a project", "请选择项目"))
        self.input.set_sensitive(bool(name and not self.busy))
        self.enable()

    def submit(self):
        if not self.send.get_sensitive():
            return
        text = self.buf.get_text(*self.buf.get_bounds(), False)
        self.mutate("/api/tasks", dict(operationID=uid(), text=text, projectID=self.project))

    def stop(self):
        if self.task and not self.busy:
            self.mutate("/api/tasks/" + self.task + "/stop", dict(operationID=uid()))

    def mutate(self, path, data):
        self.busy = True
        self.render()

        def finish(t):
            self.busy = False
            if t:
                self.buf.set_text("")
                self.task = t["id"]
                self.snapshot = t
            self.render()
            self.sidebar()
            if not t:
                self.banner.set_text(
                    tr(
                        "No confirmation. Check recent tasks before retrying.",
                        "未收到确认，重试前请查看最近任务。",
                    )
                )
            self.refresh()

        self.async_call(lambda: self.api(path, data), finish)

    def modal(self, title, parent=None, height=600):
        dialog = gtk.Window(
            title=tr("Settings", "设置") if title == tr("General", "通用") else title,
            modal=True,
            transient_for=parent or self.win,
            default_width=680,
            default_height=height,
            destroy_with_parent=True,
        )
        dialog.add_css_class("floe")
        content = margins(box(True, 14), 22)
        dialog.set_child(scroll(content))
        head = box(height_request=52)
        head.append(label(title, "title", hexpand=True, margin_start=22))
        titlebar(dialog, head)
        keys = gtk.EventControllerKey()
        keys.connect(
            "key-pressed", lambda _, key, *args: (dialog.close() or True) if key == gdk.KEY_Escape else False
        )
        dialog.add_controller(keys)
        dialog.present()
        return dialog, content

    def settings(self):
        dialog, col = self.modal(tr("General", "通用"))
        title = label(tr("Devices", "设备"), "title")
        card = box(True, 12)
        card.add_css_class("card")
        col.append(card)
        devices = box(True, 10)
        devices.add_css_class("card")
        devices.append(title)
        info = label(wrap=True, selectable=True)
        devices.append(info)
        appearance = box()
        appearance.append(label(tr("Dark appearance", "深色外观"), hexpand=True))
        switch = gtk.Switch(active=self.dark)

        def change(*_):
            self.dark = switch.get_active()
            self.theme()

        switch.connect("notify::active", change)
        appearance.append(switch)
        card.append(appearance)
        web = box(True, 10)
        web.add_css_class("card")
        col.append(web)
        row = box()
        row.append(label("WebUI", "title", hexpand=True))
        web.append(row)
        open_slot = box(margin_end=10)
        row.append(open_slot)
        control = gtk.Switch(valign=gtk.Align.CENTER)
        row.append(control)
        endpoint = label(wrap=True, selectable=True)
        web.append(endpoint)
        control.set_tooltip_text(
            tr("Paired browsers can use every workbench project.", "已配对浏览器可访问全部工作台项目。")
        )
        actions = box(spacing=10)
        more = gtk.Expander(label=tr("Options", "选项"), child=actions)
        web.append(more)
        observed = None
        updating = False

        def update(mode):
            nonlocal updating
            updating = True
            control.set_sensitive(False)
            clear(actions)
            clear(open_slot)

            def get():
                result = self.call(action="web", mode=mode)
                store = Store(self.root)
                with store.tx() as db:
                    cfg = store.config(db)
                    n = db.execute("SELECT count(*) FROM peers").fetchone()[0]
                return result, cfg, n

            def show(value):
                nonlocal updating, observed
                updating = False
                observed = value[0] if value else None
                if not value:
                    control.set_active(False)
                    endpoint.set_visible(True)
                    more.set_visible(False)
                    info.set_text(
                        tr(
                            "Device service unavailable. Run device init and device serve.",
                            "设备服务不可用，请先初始化并启动设备服务。",
                        )
                    )
                    endpoint.set_text(tr("Offline", "离线"))
                    return
                data, cfg, n = value
                title.set_text(tr("Devices", "设备") + " · " + cfg["name"])
                info.set_text(
                    tr("Online  ·  Paired devices ", "在线  ·  已配对设备 ")
                    + str(n)
                    + "\n"
                    + tr("Executor", "执行服务")
                    + "  "
                    + (tr("On", "已开启") if cfg["executor"] else tr("Off", "未开启"))
                    + "  ·  "
                    + tr("Model", "模型")
                    + "  "
                    + (cfg.get("model") or tr("Not configured", "未配置"))
                )
                control.set_active(data["enabled"])
                control.set_sensitive(data["available"])
                if data["enabled"]:
                    url = f"http://127.0.0.1:{data['port']}/"
                    endpoint.set_text("")
                    endpoint.set_visible(False)

                    def pair():
                        def display(reply):
                            if not reply:
                                return
                            popup, area = self.modal(tr("One-time pairing code", "一次性配对码"), dialog, 210)
                            area.append(
                                label(
                                    tr(
                                        "Use within 90 seconds. Do not share this code.",
                                        "请在 90 秒内使用，请勿分享此码。",
                                    ),
                                    wrap=True,
                                )
                            )
                            area.append(label(reply["ticket"], wrap=True, selectable=True))
                            glib.timeout_add_seconds(90, lambda: popup.close() or False)

                        self.async_call(lambda: self.call(action="web", mode="pair"), display)

                    def launch():
                        def done(_, result):
                            try:
                                gio.AppInfo.launch_default_for_uri_finish(result)
                            except glib.Error:
                                endpoint.set_text(url)
                                endpoint.set_visible(True)

                        gio.AppInfo.launch_default_for_uri_async(url, None, None, done)

                    open_slot.append(button(tr("Open in Browser", "打开网页"), launch, style="primary"))
                    actions.append(button(tr("Pairing code", "配对码"), pair))
                else:
                    endpoint.set_visible(not data["available"])
                    endpoint.set_text(tr("Web files missing", "缺少网页组件"))
                more.set_visible(data["enabled"] or data["preference"] != "auto")
                if data["preference"] != "auto":
                    actions.append(button(tr("Restore automatic", "恢复自动"), lambda: update("auto")))

            self.async_call(get, show)

        def toggle(*_):
            if control.get_sensitive():
                update("on" if control.get_active() else "off")

        control.connect("notify::active", toggle)
        update("status")

        def sync_status():
            if self.closed or not dialog.get_visible():
                return False
            if not updating:

                def check_status(status):
                    if not updating and status != observed and dialog.get_visible():
                        update("status")

                self.async_call(lambda: self.call(action="web", mode="status"), check_status)
            return True

        glib.timeout_add(1500, sync_status)
        col.append(devices)
        projects = box(True, 10)
        projects.add_css_class("card")
        col.append(projects)
        projects.append(label(tr("Workbench projects", "工作台项目"), "title"))

        error = label(wrap=True)

        def choose():
            popup, body = self.modal(tr("Add project", "添加项目"), dialog)
            chooser = gtk.FileChooserWidget(action=gtk.FileChooserAction.SELECT_FOLDER)
            chooser.set_create_folders(False)
            body.append(chooser)
            body.append(
                label(
                    tr(
                        "Allow text tasks in the desktop and paired browsers.",
                        "允许桌面和已配对浏览器在此项目执行文字任务。",
                    ),
                    wrap=True,
                )
            )

            def grant_selected():
                selected = chooser.get_file()
                if not selected or not selected.get_path():
                    return
                path = selected.get_path()
                allow.set_sensitive(False)

                def grant():
                    store = Store(self.root)
                    with store.tx() as db:
                        return store.grant(db, LOCAL, uid(), Path(path).name, path, False, False, workbench=True)

                def granted(g):
                    popup.close()
                    if g:
                        dialog.close()
                        self.select(g)
                    else:
                        error.set_text(
                            tr(
                                "Folder unavailable. Check ownership and the service.",
                                "文件夹不可用，请检查所有权和服务。",
                            )
                        )

                self.async_call(grant, granted)

            allow = button(tr("Allow", "授权"), grant_selected, style="primary")
            allow.set_halign(gtk.Align.END)
            body.append(allow)

        projects.append(button(tr("Add project", "添加项目"), choose, "folder-new"))
        projects.append(error)

    def review(self):
        def present(pending):
            if not pending:
                self.banner.set_text(
                    tr("No pending request. Check the service and try again.", "没有待处理请求，请检查服务状态。")
                )
                return
            dialog, col = self.modal(
                tr("Review request", "处理请求"), height=256 if "pendingQuestion" in pending["card"] else 600
            )
            args = dict(task=pending["task"], run=pending["run"], id=uid())
            card = pending["card"]
            q = card.get("pendingQuestion")
            choice = box(spacing=12)
            if q:
                args["request"] = q["requestID"]
                col.append(label(q["questions"][0]["text"], wrap=True, selectable=True))
                field = gtk.Entry(placeholder_text=tr("Answer without secrets", "请输入回答，不要填写凭据"))
                col.append(field)
                choice.append(button(tr("Answer", "回答"), lambda: dispatch(field.get_text()), style="primary"))
            else:
                approval = card["pendingApproval"]
                args["call"] = approval["callID"]
                col.append(label(approval["workspaceName"] + " / " + approval["path"], "title", True))
                col.append(label(approval["reason"], wrap=True))
                for key, heading in (
                    ("previousText", tr("Original", "原文")),
                    ("text", tr("New content", "新内容")),
                ):
                    if key in approval:
                        col.append(label(heading, "section"))
                        col.append(label(approval[key], "card", True, selectable=True))
                choice.append(button(tr("Deny", "拒绝"), lambda: dispatch(None, "deny")))
                choice.append(button(tr("Allow once", "仅允许一次"), lambda: dispatch(None, "allow")))
            feedback = label(wrap=True)
            col.append(choice)
            col.append(feedback)

            def dispatch(answer, decision=None):
                choice.set_sensitive(False)

                def finish(reply):
                    if reply:
                        dialog.close()
                    else:
                        feedback.set_text(
                            tr("Not accepted. Check the current request.", "未接受，请核对当前请求。")
                        )
                        choice.set_sensitive(True)
                    self.refresh()

                self.async_call(
                    lambda: self.call(action="resolve", args=dict(**args, decision=decision), answer=answer),
                    finish,
                )

        self.async_call(lambda: self.call(action="pending", task=self.task), present)


if __name__ == "__main__":
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    sys.exit(main())
