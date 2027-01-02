#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native GTK application. The only task transport is the owner's Unix socket."""

import argparse
import contextlib
import os
import resource
import sqlite3
import stat
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "Device"))
sys.path.insert(0, str(HERE.parent / "Tools"))
sys.path.insert(0, str(HERE))
from host import query
from data_location import Location, default_root
from desktop_ops import binding
import active_return
import access_panel
import holiday_effects
import attachment_selection
import draft_attachment
import task_inspector
import settings_search
import unsent_drafts
import desktop_preferences as prefs
import reading_panel
import local_reading
import message_menu
import history_panel
import history_attachment
import plan_execution
import goal_panel
import web_projects
import task_selection
from store import Reject, Store, digest, encode, uid
from workbench import LOCAL, draft


def main():
    p = argparse.ArgumentParser(prog="floe-linux desktop")
    p.add_argument("--state-root", type=Path, default=default_root())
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
    location = Location()
    args.location = location if args.state_root.absolute() == location.default else None
    with contextlib.ExitStack() as lifetime:
        try:
            args.state_root = lifetime.enter_context(location.session(args.state_root))
        except (OSError, ValueError, Reject, sqlite3.Error):
            zh = (args.language or GLib.get_language_names()[0]).startswith("zh")
            error = gtk.MessageDialog(
                text=tr("Cannot open the data folder", "无法打开数据目录"),
                secondary_text=tr("Reconnect the drive and check folder permissions, then reopen Floe.",
                                  "请重新连接存储设备、检查目录权限，再打开 Floe。"),
                buttons=gtk.ButtonsType.CLOSE, message_type=gtk.MessageType.ERROR)
            loop = glib.MainLoop()
            error.connect("response", lambda *_: loop.quit())
            error.present()
            loop.run()
            error.destroy()
            return 1
        return start_desktop(args)


def start_desktop(args):
    global zh
    args.preferences = prefs.load(args.state_root)
    zh = prefs.language(args.preferences, args.language, glib.get_language_names()[0]) == "zh"
    return _run_workbench(args)


def _activation_scope(root):
    """Local routing only. No reads of identity contents, no SQLite transaction."""
    address = os.getenv("DBUS_SESSION_BUS_ADDRESS", "")
    if ";" in address or not address.startswith(("unix:path=/", "unix:abstract=")):
        return None
    display = tuple(os.fsencode(os.getenv(k, "")).hex() for k in (
        "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XDG_SESSION_ID", "GDK_BACKEND"
    ))
    if not any(display[:2]) or os.getenv("WAYLAND_SOCKET"):
        return None
    try:
        with prefs._directory(root) as fd:
            folder = os.fstat(fd)
            db = prefs._record(fd, "devices.sqlite3", sys.maxsize)
            identity = prefs._record(fd, "identity", 32)
            if db is None or identity is None or identity.st_size != 32:
                return None
            owner = (folder.st_dev, folder.st_ino, db.st_dev, db.st_ino,
                     identity.st_dev, identity.st_ino, identity.st_mtime_ns)
        # Only reuse the same installed generation, including after an in-place upgrade.
        bundle = []
        for path in (HERE / "desktop.py", HERE.parent / "floe-linux-core", HERE.parent / "FloeCoreHost"):
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode):
                return None
            bundle.append((info.st_dev, info.st_ino, info.st_ctime_ns, info.st_size))
        return digest(encode((os.geteuid(), display, owner, bundle)))
    except (OSError, ValueError, Reject, RuntimeError):
        return None


def _activation_chain(win):
    windows = list(gtk.Window.list_toplevels())
    chain = [win]
    while True:
        children = [w for w in windows if w.get_visible() and w.get_modal() and w.get_transient_for() == win]
        if not children:
            return chain
        win = next((w for w in children if w.is_active()), children[-1])
        windows.remove(win)
        chain.append(win)


def _present_workbench(win, same_instance=None):
    # Modal editors are transient Gtk.Windows, not necessarily application windows.
    chain = _activation_chain(win)

    def present():
        for child in chain[1:]:
            check = vars(child).get("_review_can_present")
            if check is not None and not check():
                return
        for item in chain:
            item.unminimize()
        chain[-1].present()

    def checked():
        if same_instance and same_instance() and _activation_chain(win) == chain:
            present()

    # Only one copy editor can own this window. Its nested prompt shares the check.
    for child in chain[1:]:
        verify = vars(child).get("_check_copy_activation")
        if verify is not None:
            verify(checked)
            return
    present()


def _run_workbench(args):
    scope = _activation_scope(args.state_root)
    if scope:
        try:
            bus = gio.bus_get_sync(gio.BusType.SESSION, None)
        except glib.Error:
            scope = None  # No usable local session bus. Keep standalone startup.
    name = "org.floeagent.Workbench"
    if scope:
        name += ".s" + scope
    flags = gio.ApplicationFlags.FLAGS_NONE if scope else gio.ApplicationFlags.NON_UNIQUE
    app = gtk.Application(application_id=name, flags=flags)
    current = None
    opening = False

    def start(sender):
        nonlocal current, opening
        global ui
        if opening or sender != app or (scope and _activation_scope(args.state_root) != scope):
            return
        if current is not None:
            if not current.closed and current.win.get_application() == app:
                _present_workbench(current.win, lambda: (
                    not current.closed and current.win.get_application() == app
                    and (not scope or _activation_scope(args.state_root) == scope)
                ))
            return
        opening = True
        try:
            ui = current = Window(app, args)
        finally:
            opening = False

    app.connect("activate", start)
    if scope:
        # Let GApplication arbitrate simultaneous launches. Forward only the
        # standard empty Activate, without argv, cwd, environment or task data.
        try:
            if not app.register(None):
                sys.exit(tr("Could not register the window.", "无法登记工作台窗口。"))
            if app.get_is_remote():
                if _activation_scope(args.state_root) != scope:
                    sys.exit(tr("The workbench changed. Open it again.", "工作台已更换，请重新打开。"))
                bus.call_sync(name, "/" + name.replace(".", "/"), "org.freedesktop.Application",
                              "Activate", glib.Variant("(a{sv})", ({},)), None,
                              gio.DBusCallFlags.NO_AUTO_START, 5000, None)
                return 0
        except glib.Error:
            # An activation may already have arrived. Never retry or dispatch an action.
            sys.exit(tr("Could not confirm activation. Check the open window.",
                        "未能确认唤起，请查看已打开的窗口。"))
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
    if icon in ("gear", "window-close"):
        row.append(
            gtk.Image.new_from_file(
                str(HERE / ("settings-symbolic.svg" if icon == "gear" else "close-symbolic.svg"))
            )
        )
    elif icon:
        row.append(gtk.Image.new_from_icon_name(icon + "-symbolic"))
    if not only:
        row.append(label(title, hexpand=True))
    b.set_child(row)
    b.set_tooltip_text(title)
    b.update_property([gtk.AccessibleProperty.LABEL], [title])
    if fn is not None:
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
    copy_guard = None
    draft_source = None
    accepted_refresh = None
    center_position = None
    center_rows = ()
    pending_project = None

    def __init__(self, app, args):
        from library_panel import Files, Library

        self.library = Library(self, sys.modules[__name__])
        self.center_scope = None
        self.page = "task"
        self.inspector_open = False
        self.inspector_width = 340
        self.art = self.tools = self.temp = None
        self.return_to = "task"
        self.positions = {}
        self.model_name = ""
        self.space_files = Files(self, sys.modules[__name__])
        self.task_files = Files(self, sys.modules[__name__], fixed=True)
        self.root = args.state_root
        self.location = getattr(args, "location", None)
        self.pool = ThreadPoolExecutor(max_workers=2)
        self.win = gtk.ApplicationWindow(
            application=app, title="Floe Agent", default_width=1180, default_height=800
        )
        self.win.add_css_class("floe")
        self.win.set_size_request(640, 470)
        app.set_accels_for_action("win.settings", ["<Primary>comma"])
        settings = gio.SimpleAction.new("settings", None)
        settings.connect("activate", lambda *_: self.library.dismiss() or self.settings())
        self.win.add_action(settings)
        for name, key, invoke in (
            ("new", "n", lambda: self.recovery.new()),
            ("find", "f", lambda: self.library.search(True)),
            ("search", "<Shift>f", self.library.search),
            ("sidebar", "b", self.toggle),
            ("files", "<Alt>0", self.toggle_inspector),
            ("stop", "period", lambda: self.temp.cancel() if self.temp else self.page == "task" and self.stop()),
            ("quit", "q", self.win.close),
        ):
            action = gio.SimpleAction.new(name, None)
            action.connect("activate", lambda *_, fn=invoke: self.library.dismiss() or fn())
            self.win.add_action(action)
            app.set_accels_for_action("win." + name, ["<Primary>" + key])
        self.win.connect("close-request", self.close)
        self.closed = False
        self.close_prompt = None
        self.saved_selection = None
        self.project = self.task = self.state = self.snapshot = self.busy = None
        self.loading = False
        self.generation = 0
        self.expanded = set()
        self.overrides = {}
        self.files = []
        self.task_mode = "agent"
        self.mode = "enqueue"
        self.persisted_operation = None
        self.edit = self.pending_save = None
        self.composing = False
        self.preferences = getattr(args, "preferences", None) or prefs.load(self.root)
        self.dark = prefs.theme(
            self.preferences, args.theme, gtk.Settings.get_default().get_property("gtk-application-prefer-dark-theme")
        )
        self.css = gtk.CssProvider()
        gtk.StyleContext.add_provider_for_display(gdk.Display.get_default(), self.css, 800)
        self.theme()
        self.rail_width = 220
        shell = gtk.Paned(orientation=gtk.Orientation.HORIZONTAL)
        shell.add_css_class("workspace-split")
        shell.set_resize_start_child(False)
        shell.set_resize_end_child(True)
        shell.set_shrink_start_child(False)
        shell.set_shrink_end_child(True)
        self.win.set_child(shell)
        self.rail = box(True, width_request=189, hexpand=False)
        self.rail.add_css_class("rail")
        self.rail.add_css_class("workspace-rail")
        shell.set_start_child(self.rail)
        frame = box()
        head = box(height_request=52, width_request=self.rail_width, hexpand=False)
        self.rail_head = head
        head.set_css_classes(["rail-head"])
        head.append(box(hexpand=True))
        head.append(button(tr("Search", "搜索"), self.library.search, "system-search", only=True))
        head.append(button(tr("Hide sidebar", "收起侧栏"), self.toggle, "sidebar-show", only=True))
        frame.append(head)
        self.search = gtk.SearchEntry(visible=False)
        self.search.connect("search-changed", lambda *_: self.sidebar())
        self.search.connect("stop-search", lambda *_: (self.search.set_text(""), self.search.hide()))
        self.rail.append(self.search)
        self.new = button(tr("New task", "新建任务"), lambda: self.recovery.new(), "document-new")
        self.rail.append(self.new)
        self.center = False
        self.center_name = tr("Task center", "任务中心")
        self.center_button = button(self.center_name, self.show_center, "view-list")
        self.rail.append(self.center_button)
        self.space_button = button(tr("Space", "空间"), lambda: self.library.space(self.project), "view-grid")
        self.art_button = button(tr("Creative", "创意模式"), self.creative, "applications-graphics")
        self.rail.append(self.space_button)
        self.rail.append(self.art_button)
        for item in (self.new, self.center_button, self.space_button, self.art_button):
            item.add_css_class("nav-link")
        self.new.set_margin_top(8)
        self.rail.append(gtk.Separator(margin_top=8, margin_bottom=6))
        self.nav = box(True)
        self.rail.append(scroll(self.nav))
        gear = button(tr("Settings", "设置"), self.settings, "gear", only=True)
        gear.set_halign(gtk.Align.START)
        gear.set_size_request(44, 44)
        glyph = gear.get_child().get_first_child()
        glyph.set_pixel_size(21)
        glyph.set_from_paintable(gtk.IconPaintable.new_for_file(
            gio.File.new_for_path(str(HERE / "settings-symbolic.svg")), 21, 1))
        gear.add_css_class("home-gear")
        self.rail.append(gtk.Separator(margin_bottom=3))
        self.rail.append(gear)

        main = box(True, hexpand=True)
        shell.set_end_child(main)
        shell.set_position(self.rail_width - 1)
        bar = box(spacing=5)
        bar.add_css_class("toolbar")
        bar.add_css_class("workspace-bar")
        self.show_panel = button(tr("Show sidebar", "展开侧栏"), self.toggle, "sidebar-show", only=True)
        self.show_panel.set_visible(False)
        bar.append(self.show_panel)
        self.back = button(tr("Back", "返回"), self.back_to_page, "go-previous", only=True)
        bar.append(self.back)
        self.sections = box(spacing=0, width_request=168, homogeneous=True)
        self.sections.set_valign(gtk.Align.CENTER)
        self.sections.add_css_class("segmented")
        self.files_tab = button(tr("Files", "文件"), lambda: self.navigate("files"))
        self.tools_tab = button(tr("Toolbox", "工具箱"), self.open_tools)
        for tab in (self.files_tab, self.tools_tab):
            tab.get_child().get_first_child().set_xalign(0.5)
        self.sections.append(self.files_tab)
        self.sections.append(self.tools_tab)
        bar.append(self.sections)
        self.root_button = button(tr("Choose a project", "选择项目"), self.space_files.choose, "folder")
        self.root_button.get_child().get_last_child().set_max_width_chars(17)
        bar.append(self.root_button)
        heading = box(True, 1, hexpand=True, margin_start=6, valign=gtk.Align.CENTER)
        self.title = label("", "title")
        self.title.add_css_class("page-heading")
        self.subtitle = label("", "small")
        heading.append(self.title)
        heading.append(self.subtitle)
        bar.append(heading)
        self.temporary_button = button(
            tr("Temporary Chat", "临时聊天"), self.begin_temporary, "chat", only=True
        )
        bubble = gtk.IconPaintable.new_for_file(gio.File.new_for_path(str(HERE / "temporary-symbolic.svg")), 18, 1)
        self.temporary_button.get_child().get_first_child().set_from_paintable(bubble)
        bar.append(self.temporary_button)
        self.running = active_return.Shortcut(self, sys.modules[__name__])
        self.pending_return = active_return.Pending(self, sys.modules[__name__])
        bar.append(self.pending_return.slot)
        bar.append(self.running.button)
        self.recovery = unsent_drafts.Recovery(self, sys.modules[__name__])
        bar.append(self.recovery.button)
        self.more = button(tr("Conversation actions", "会话操作"), self.current_menu, "view-more", only=True)
        bar.append(self.more)
        self.find_tasks = button(tr("Find in conversation", "查找当前会话"), lambda:self.library.search(True), "system-search", only=True)
        bar.append(self.find_tasks)
        self.all_tasks = button(self.center_name, self.show_center, "go-previous", only=True)
        bar.append(self.all_tasks)
        self.home_selection = None
        self.inspector = task_inspector.Inspector(self, sys.modules[__name__])
        bar.append(self.inspector.button)
        bar.set_hexpand(True)
        frame.append(bar)
        titlebar(self.win, frame, True)
        self.pages = gtk.Stack(hhomogeneous=False, vhomogeneous=False, hexpand=True, vexpand=True)
        self.page_overlay = gtk.Overlay(child=self.pages, hexpand=True, vexpand=True)
        self.ambient = holiday_effects.ambient.field_class()(self.win, self)
        scenery = gtk.Overlay(child=self.ambient, hexpand=True, vexpand=True)
        scenery.add_overlay(self.page_overlay)
        scenery.set_measure_overlay(self.page_overlay, True)
        main.append(scenery)
        self.split = gtk.Paned(orientation=gtk.Orientation.HORIZONTAL)
        self.split.set_resize_start_child(True)
        self.split.set_resize_end_child(False)
        self.split.set_shrink_start_child(False)
        self.split.set_shrink_end_child(False)
        self.pages.add_named(self.split, "task")
        self.pages.add_named(self.space_files.page, "files")
        self.body = box(True, vexpand=True, margin_bottom=14)
        self.split.set_start_child(self.body)
        self.split.set_end_child(self.inspector.stack)
        self.inspector.stack.set_visible(False)
        self.overview = box(True, 8, margin_bottom=10)
        self.overview_scroll = scroll(self.overview)
        self.center_restore = history_panel.ScrollRestore(sys.modules[__name__], self.overview_scroll)
        self.center_restore.on_input = self.center_scrolled
        self.archived = False
        self.lookup = 0
        self.center_pages = []
        self.center_key = self.search_back = self.center_return = self.center_pending = self.draft_focus = None
        center_page = box(True)
        filters = box(spacing=10)
        filters.add_css_class("filterbar")
        self.filters=[]
        for archive,name in enumerate((tr("Current","当前任务"),tr("Archived","已归档"))):
            item = button(name,lambda i=archive:self.filter_center(bool(i)))
            self.filters.append(item)
            filters.append(item)
        self.center_find = gtk.SearchEntry(placeholder_text=tr("Search tasks or messages","搜索任务或消息"),hexpand=True)
        self.center_find.connect("changed", self.cancel_lookup)
        self.center_find.connect("search-changed", lambda *_:self.show_overview() if self.center else None)
        self.center_find.connect("stop-search",lambda *_:self.center_find.set_text(""))
        filters.append(self.center_find)
        center_page.append(filters)
        self.selection = task_selection.Selection(self, sys.modules[__name__], center_page)
        self.selection.done.connect("notify::visible", lambda b, *_: self.running.button.set_sensitive(not b.get_visible()))
        center_page.append(self.overview_scroll)
        self.pages.add_named(center_page, "center")
        self.compact_detail = False
        self.layout_key = None

        def resize(*_):
            self.fit_sidebar(shell)
            width = main.get_width()
            if width <= 0:
                return True
            shown = self.page == "task" and self.inspector_open
            browser = self.inspector.browser if shown else None
            narrow = width < 760
            full = shown and (narrow or bool(browser and browser.expanded))
            key = (width, shown, full, self.page, id(browser))
            if key != self.layout_key:
                if browser:
                    browser.layout(narrow)
                self.body.set_visible(not full)
                self.inspector.stack.set_visible(shown)
                self.compact_detail = full
                self.find_tasks.set_visible(bool(self.page == "task" and self.snapshot and not full))
                self.layout_key = key
                self.header()
            if self.page == "task" and self.snapshot and self.snapshot.get("pendingID"):
                self.pending_return.sync()
            else:
                self.pending_return.clear()
            if shown and not full:
                limit = min(520, width - 436)
                if self.last_split != width:
                    self.split.set_position(width - min(limit, self.inspector_width))
                    self.last_split = width
                pos = self.split.get_position()
                self.inspector_width = max(280, min(limit, width - pos))
                if pos != width - self.inspector_width:
                    self.split.set_position(width - self.inspector_width)
            else:
                self.last_split = None
            panels = [
                (self.body, self.body.get_width() + 2 * self.body.get_margin_start()),
                (self.overview, width),
            ]
            if self.temp:
                panels.append((self.temp.page, width))
            for child, area in panels:
                pad = max(16, (area - 800) // 2)
                if child.get_margin_start() != pad:
                    child.set_margin_start(pad)
                    child.set_margin_end(pad)
            return True

        self.last_split = None
        main.add_tick_callback(resize)
        self.empty = box(True, 12, valign=gtk.Align.CENTER, halign=gtk.Align.CENTER, vexpand=True)
        logo = gtk.Image.new_from_file(str(HERE.parent / "public/brand.png"))
        logo.set_pixel_size(52)
        self.holidays = holiday_effects.Welcome(self, sys.modules[__name__], logo)
        bar.insert_child_after(self.holidays.ribbon, heading)
        self.holidays.ribbon.connect("notify::visible", lambda art, *_: heading.set_hexpand(not art.get_visible()))
        self.empty.append(self.holidays.view)
        welcome = label(tr("What should Floe do today?", "今天想让 Floe 完成什么？"), "title")
        welcome.add_css_class("page-heading")
        self.empty.append(welcome)
        self.body.append(self.empty)
        thread = box(True, 20, margin_top=24, margin_bottom=24)
        thread.add_css_class("workspace-messages")
        self.feed = scroll(thread)
        self.body.append(self.feed)
        self.reader = reading_panel.Reader(self,sys.modules[__name__])
        self.body.append(self.reader.layout)
        self.earlier = history_panel.Earlier(self, sys.modules[__name__])
        self.body.append(self.earlier.layout)
        thread.append(self.earlier.start)
        self.past = box(True, 12)
        thread.append(self.past)
        self.last_past = None
        self.reading_history = False
        self.prompt = label("", "pill", True, halign=gtk.Align.END, selectable=True)
        self.answer = label("", "answer", True, selectable=True)
        self.plan_title = label(tr("Proposed plan", "建议计划"), "section")
        self.plan = label("", "answer", True, selectable=True)
        self.goals = goal_panel.Goals(self, sys.modules[__name__])
        self.plan_actions = plan_execution.PlanActions(self, sys.modules[__name__])
        self.body.insert_child_after(self.plan_actions.top, self.empty)
        self.phase = label("", "small")
        self.prompt_row = message_menu.regular(self, sys.modules[__name__], self.prompt, "prompt")
        self.answer_row = message_menu.regular(
            self, sys.modules[__name__], self.answer, "answer",
            excerpt=lambda: bool((self.snapshot or {}).get("notice")),
        )
        self.originals = box(True, 4, visible=False)
        self.last_originals = None
        for w in (self.prompt_row, self.originals, self.plan_title, self.plan, self.plan_actions.inline, self.answer_row, self.phase, self.goals.review):
            thread.append(w)
        self.actions = box(spacing=8)
        thread.append(self.actions)
        self.upcoming = box(True, 4)
        thread.append(self.upcoming)
        self.banner = label("", "small", True, margin_bottom=10)
        self.body.append(self.banner)
        self.setup = button(
            tr("Set up model", "配置模型"), lambda: self.settings(1), "preferences-other", "primary"
        )
        self.setup.set_halign(gtk.Align.CENTER)
        self.setup.set_margin_bottom(12)
        self.setup.set_visible(False)
        self.body.append(self.setup)
        self.answer_controls = box(spacing=8)
        self.answer_controls.set_visible(False)
        self.body.append(self.answer_controls)
        self.failed_request = None
        self.failed_button = button(tr("Edit in New Task", "在新任务中编辑"), self.edit_failed, "document-edit")
        self.failed_button.set_halign(gtk.Align.START)
        self.failed_button.set_margin_bottom(8)
        self.failed_button.set_visible(False)
        self.body.append(self.failed_button)
        self.body.append(self.goals.card)
        self.composer = box(True, 5)
        self.composer.add_css_class("compose")
        self.composer.add_css_class("workspace-input")
        self.chips = box(True, 2)
        self.composer.append(self.chips)
        top = box(spacing=6)
        self.input = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR, top_margin=4, left_margin=5, right_margin=5)
        self.input.set_editable(False)
        self.buf = self.input.get_buffer()
        self.buf.connect("changed", self.changed)
        self.buf.connect("mark-set", self.selection_changed)
        self.input.connect("notify::has-focus", self.home_focus)
        self.win.connect("notify::is-active", self.draft_window_focus)
        self.input.connect("preedit-changed", self.preedit)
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
        self.send.add_css_class("workspace-send")
        self.halt = button(tr("Stop", "停止"), self.stop, "media-playback-stop", only=True)
        self.halt.set_valign(gtk.Align.START)
        top.append(self.halt)
        top.append(self.send)
        self.composer.append(top)
        self.message_size_hint = label(
            tr("Message too long. Shorten it to 16,384 bytes or less before sending.",
               "消息过长，请缩短至 16,384 字节以内再发送。"),
            "small", True, visible=False,
        )
        self.composer.append(self.message_size_hint)
        bottom = box(spacing=4)
        self.model_button = button(tr("Model", "模型"), lambda: self.settings(1), "preferences-other")
        self.model_label = self.model_button.get_child().get_last_child()
        self.model_label.set_max_width_chars(14)
        self.assign = button(tr("Choose a project", "选择项目"), self.pick_project, "folder")
        self.scope = self.assign.get_child().get_last_child()
        self.scope.set_max_width_chars(17)
        self.mode_label = button(tr("Mode", "模式"), self.choose_task_mode, "system-run")
        self.mode_names = {"agent": tr("Agent","智能体"), "chat": tr("Chat","聊天"), "plan": tr("Plan","计划")}
        self.policy = button(tr("Permissions", "权限"), self.policy_details, "security-high")
        self.effort_button = button(tr("Reasoning effort", "思考强度"), self.choose_effort, "speedometer")
        self.strategy = button("", self.switch_mode)
        for item in (self.model_button, self.effort_button, self.assign, self.mode_label, self.strategy, self.policy):
            item.add_css_class("composer-control")
            bottom.append(item)
        self.draft_editor = self.attachment_picker = None
        self.attach = button(
            tr("Attach text", "添加文本附件"),
            self.choose_attachment,
            "mail-attachment",
            only=True,
        )
        self.attach.set_valign(gtk.Align.START)
        top.prepend(self.attach)
        self.enlarge = button(tr("Edit draft", "编辑草稿"), self.editor, "view-fullscreen", only=True)
        self.enlarge.set_valign(gtk.Align.START)
        top.insert_child_after(self.enlarge, overlay)
        for action in (self.enlarge, self.attach, self.strategy):
            action.add_css_class("workspace-action")
        self.input.set_tooltip_text(tr("Ctrl+Enter to send", "Ctrl+回车发送"))
        controls = gtk.ScrolledWindow(child=bottom, propagate_natural_height=True)
        controls.set_policy(gtk.PolicyType.AUTOMATIC, gtk.PolicyType.NEVER)
        self.composer.append(controls)
        self.feed.connect("notify::visible", self.sync_answer)
        self.body.connect("notify::visible", self.sync_answer)
        self.feed.connect("notify::visible", self.sync_failed)
        self.body.connect("notify::visible", self.sync_failed)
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
        if hasattr(self, "holidays"):
            source += self.holidays.styles(self.dark)
        self.css.load_from_data(source.encode())

    def close(self, *_):
        if self.closed:
            return False
        if getattr(self, "tools", None) and self.tools.defer_close():
            return True
        if self.close_prompt is not None or (self.copy_guard and self.copy_guard()):
            return True
        if self.temp:
            self.temp.discard()
        elif self.edit is not None:
            # A send may still consume the committed revision. Do not write over it.
            if self.busy:
                saved = self.draft_values() == self.edit and self.edit["operationID"] == self.persisted_operation
            else:
                saved = self.flush(timeout=0.1)
            if not saved:
                self.confirm_draft_close()
                return True
        self.finish_close()
        return False

    def confirm_draft_close(self):
        self.cancel_save()
        owner = self.generation, self.project, self.task, self.draft_values()
        prompt, actions = self.modal(tr("Unsaved Draft", "草稿尚未保存"), width=420, height=225)
        self.close_prompt = prompt
        actions.append(label(tr(
            "Keep editing to copy your text or try closing again. Discarding leaves the saved draft unchanged.",
            "可以继续编辑，复制文字或稍后再试。放弃本窗口的更改不会影响已保存的草稿。"
        ), "small", True))

        def resume(*_):
            if self.close_prompt is prompt:
                self.close_prompt = None

        def discard():
            if self.close_prompt is not prompt or self.closed:
                return
            prompt.close()
            # A late action may have replaced the editor while the prompt was open.
            if (self.edit and not self.temp and
                    owner == (self.generation, self.project, self.task, self.draft_values())):
                self.finish_close()
                self.win.destroy()

        prompt.connect("unrealize", resume)
        keep = button(tr("Keep Editing", "继续编辑"), prompt.close, style="primary")
        actions.append(keep)
        actions.append(button(tr("Discard and Close", "放弃更改并关闭"), discard, style="destructive-action"))
        keep.grab_focus()

    def finish_close(self):
        self.closed = True
        self.pending_return.drafts.clear()
        self.pending_return.positions.clear()
        self.library.dismiss()
        self.holidays.close()
        self.cancel_save()
        self.running.cancel()
        self.recovery.cancel()
        self.inspector.reset()
        self.reader.cancel.set()
        self.earlier.cancel.set()
        if self.art:
            self.art.close()
        self.pool.shutdown(wait=False, cancel_futures=True)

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

    def contents(self):
        return self.buf.get_text(*self.buf.get_bounds(), False)

    def changed(self, *_):
        if self.snapshot and self.snapshot.get("failedPrompt"):
            self.sync_failed()
        self.enable()
        if self.edit is None:
            return
        self.edit["operationID"] = uid()
        self.queue_save()

    def selection_changed(self, buf, _position, mark):
        if self.edit and mark in (buf.get_insert(), buf.get_selection_bound()):
            self.queue_save()

    def cancel_save(self):
        if self.pending_save:
            glib.source_remove(self.pending_save)
            self.pending_save = None

    def queue_save(self):
        if self.closed:
            return
        self.cancel_save()
        owner = self.edit

        def later():
            self.pending_save = None
            if not self.closed and not self.busy and self.edit is owner:
                self.flush()
            return False

        self.pending_save = glib.timeout_add(300, later)

    def draft_values(self):
        updated = dict(
            self.edit,
            content=self.contents(),
            files=self.files.copy(),
            mode=self.mode,
            taskMode=self.task_mode,
            cursor=self.buf.get_iter_at_mark(self.buf.get_insert()).get_offset(),
            anchor=self.buf.get_iter_at_mark(self.buf.get_selection_bound()).get_offset(),
        )
        if self.home_selection and self.home_selection[:2] == (self.generation, self.edit["operationID"]):
            updated["cursor"], updated["anchor"] = self.home_selection[2:]
        if self.saved_selection and self.saved_selection[0] == self.edit["operationID"]:
            updated["cursor"], updated["anchor"] = self.saved_selection[1:]
        return updated

    def draft_owner(self, store):
        # A service restart keeps the private root, database and identity file.
        # Check metadata only. Never read the service key into the UI.
        db = store.path.lstat()
        try:
            info = (store.root / "identity").lstat()
            identity = info.st_dev, info.st_ino, info.st_mtime_ns
        except FileNotFoundError:
            identity = None
        return self.project, self.task, store.identity, db.st_dev, db.st_ino, identity

    def retain_unsaved(self):
        if not self.edit or self.temp or not self.draft_source:
            return False
        try:
            store = Store(self.root)
            if self.draft_owner(store) != self.draft_source:
                return False
            if self.state and self.flush(timeout=0.025):
                return False
            # A failed save alone can't distinguish a conflict from lost access.
            draft(store, self.project, self.task, timeout=0.025)
        except Reject:
            return False
        except (OSError, ValueError, sqlite3.Error):
            pass  # Keep the buffer hidden until the next authoritative read.
        return True

    def flush(self, *, timeout=3):
        if vars(self).get("_copy_wait") is not None:
            return False
        if self.edit is None:
            return True
        updated = self.draft_values()
        # Undoing or retyping identical text can leave a fresh operation ID
        # even when the editor and selection match the stored draft.
        if updated == self.edit and self.edit["operationID"] == self.persisted_operation:
            return True
        try:
            store = Store(self.root)
            if self.draft_source and self.draft_owner(store) != self.draft_source:
                raise Reject("notShared")
            snapshot = getattr(self, "snapshot", None)
            # A failed first save on a queued successor must not silently
            # create a draft on the old turn after the next refresh.
            if (snapshot and snapshot.get("id") == self.task and snapshot.get("nextTask")
                    and updated["revision"] is None):
                raise Reject("conflict")
            self.edit = draft(store, self.project, self.task, updated, timeout=timeout, snapshot=snapshot)
            self.persisted_operation = self.edit["operationID"]
            return True
        except (OSError, ValueError, Reject, sqlite3.Error):
            self.banner.set_text(tr("Draft not saved. Copy it before leaving.", "草稿未保存，离开前请先复制。"))
            return False

    def load_draft(self, *, moved=False, prepared_home=None):
        self.access_ticket = (None, None)
        self.files = []
        self.task_mode = "agent"
        self.mode = "enqueue"
        self.edit = None
        try:
            store = Store(self.root)
            self.draft_source = self.draft_owner(store)
            if prepared_home is None:
                row = draft(store, self.project, self.task)
            else:
                row = prepared_home
        except (OSError, ValueError, Reject, sqlite3.Error):
            self.buf.set_text("")
            return
        row = dict(row, taskMode=prefs.draft_mode(row, self.task, self.task_modes(), self.preferences))
        # Clearing a selection before installing another releases X11 PRIMARY.
        # Its late clear event would collapse the new selection and autosave it.
        # Keep selection ownership across the replacement, with no shared undo.
        content = row["content"]
        if self.buf.get_has_selection() and row["cursor"] != row["anchor"]:
            self.buf.begin_irreversible_action()
            try:
                self.buf.insert(self.buf.get_start_iter(), content)
                self.buf.select_range(
                    self.buf.get_iter_at_offset(row["cursor"]), self.buf.get_iter_at_offset(row["anchor"])
                )
                self.buf.delete(self.buf.get_iter_at_offset(len(content)), self.buf.get_end_iter())
            finally:
                self.buf.end_irreversible_action()
        else:
            if not moved or self.contents() != content:
                self.buf.set_text(content)
            self.buf.select_range(
                self.buf.get_iter_at_offset(row["cursor"]), self.buf.get_iter_at_offset(row["anchor"])
            )
        self.edit = row
        self.persisted_operation = row["operationID"]
        self.task_mode = row.get("taskMode", "agent")
        self.files = row.get("files", []).copy()
        self.mode = self.overrides.get(self.task, row.get("mode", "enqueue"))

    @staticmethod
    def scope_available(state, project):
        if project is None:
            return state.get("ordinaryTasks") is True
        return any(p["id"] == project for p in state["projects"])

    def ordinary(self):
        return self.project is None and self.scope_available(self.state or {}, None)

    def accepted_here(self):
        # Keep only the acknowledged operation and its owner. The current run
        # may already be finished, and access may have changed since the reply.
        key, owner, operation = self.accepted_refresh
        if (self.page != "task" or self.temp or self.closed or owner != self.draft_source
                or key[:2] != (self.project, self.task) or key[-1] != self.generation):
            return False
        try:
            store = Store(self.root)
            if owner != self.draft_owner(store):
                return False
            with store.tx(timeout=0.025) as db:
                if task_inspector.current(store, db, key).get("nextTask"):
                    return False
                receipt = db.execute("SELECT 1 FROM local_ops WHERE id=? AND receipt=?",
                                     (operation, encode(dict(task=self.task)))).fetchone()
            return bool(receipt) and owner == self.draft_owner(store)
        except task_inspector.ERRORS:
            return False

    def _refresh_lost(self):
        self.cancel_save()
        if not self.retain_unsaved():
            self.files = []
            self.edit = self.saved_selection = self.home_selection = None
            self.buf.set_text("")
        self.model_name = ""
        self.state = self.snapshot = None
        self.space_files.invalidate()
        self.task_files.invalidate()
        self.close_inspector()
        if self.edit:
            self.remember_draft_selection()

    def refresh(self, *, invalidate=False):
        if self.closed:
            return False
        if self.loading or self.busy:
            if self.loading and invalidate:
                # Discard the pending list on arrival, then read once more.
                # Keep the inspector and draft bound to the same task.
                self.loading = object()
            return True
        self.loading = request = object()
        target = (self.project, self.task, self.generation)

        last_binding = self.state and self.state.get("modelBinding")
        review = self.earlier.review()
        previous = self.snapshot
        timed_out = object()
        waiting = vars(self).get("_copy_wait")
        plan_edit = vars(self).get("_plan_edit")
        proof = observed = None

        def read():
            nonlocal proof, observed
            try:
                observed = state = self.call(action="desktop")
                detail = (
                    self.call(action="compose", mode="read", task=target[1])
                    if target[1] and self.scope_available(state, target[0])
                    else None
                )
            except TimeoutError:
                if waiting:
                    waiting.check_hidden()
                return timed_out
            if detail and ("projectID" not in detail or detail["projectID"] != target[0] or detail["id"] != target[1]):
                detail = None
            if detail:
                history_attachment.recent(self.root, detail, previous)
            model = None
            if not last_binding or state.get("modelBinding") != last_binding:
                try:
                    model = self.call(action="provider", mode="read").get("model", "")
                except (OSError, Reject, ValueError):
                    model = ""
            if waiting:
                proof = waiting(state, detail)
            return state, detail, model, not review or (detail and review[0]())

        def finish(value):
            stale = self.loading is not request
            self.loading = False
            if stale or self.busy or target != (self.project, self.task, self.generation):
                self.refresh()
                return
            if waiting is not vars(self).get("_copy_wait"):
                return
            if value is timed_out:
                # Only the two read calls above can defer teardown. A rejected
                # request or ambiguous failure still takes the offline path.
                if waiting and waiting.permitted(observed):
                    return
                pause = getattr(getattr(self, "copy_guard", None), "pause_copy", None)
                if not waiting and pause and pause(observed):
                    self.state = self.snapshot = None
                    return
                value = None
            if waiting and value:
                if not waiting.valid(proof):
                    value = None
                elif proof is local_reading.COPY_MISSING:
                    waiting.missing()
                    return
            if plan_edit and vars(self).get("_plan_edit") is plan_edit:
                plan_edit(value, observed)
            added, self.pending_project = self.pending_project, None
            retained = self.edit if self.state is None and not waiting else None
            save_error = None
            if value:
                self.accepted_refresh = None
                state, detail, model, valid = value
                if retained:
                    try:
                        store = Store(self.root)
                        same = self.draft_source == self.draft_owner(store)
                        if same:
                            # Access can change between the socket reply and this UI callback.
                            draft(store, self.project, self.task, timeout=0.025)
                    except Reject:
                        same = False
                    except (OSError, ValueError, sqlite3.Error):
                        return  # Still offline. Do not expose an unverified buffer.
                    if (not same or not self.scope_available(state, self.project)
                            or self.task and (not detail or detail["run"] != retained.get("run", detail["run"]))):
                        self.edit = self.saved_selection = self.home_selection = None
                        self.files = []
                        self.buf.set_text("")
                        retained = None
                if review:
                    review[1](valid)
                if model is not None:
                    self.model_name = model
                # An inspector may have closed since the last identical snapshot.
                latest = None
                if (
                    detail
                    and self.page == "task"
                    and detail["nextTask"]
                    and not retained
                    and not self.earlier.origin
                    and not self.reader.origin
                    and not self.inspector_open
                    and not self.files
                    and not self.reading_history
                    and not getattr(self, "schedule_window", None)
                    and not vars(self).get("_plan_edit")
                    and not self.contents()
                    and not self.composing
                ):
                    latest = next(
                        (
                            v["id"]
                            for v in state["tasks"]
                            if not v.get("archived") and v["id"] != self.task
                            and v["thread"] == detail["thread"] and v["projectID"] == self.project
                        ),
                        None,
                    )
                if not added and not latest and self.state == state and self.snapshot == detail and self.edit is not None:
                    self.plan_actions.awaiting = None
                    self.recovery.sync()
                    self.inspector.sync()
                    return
                for item in state["tasks"]:
                    # Older daemons do not publish native thread actions.
                    item.setdefault("pinned", False)
                preserve_rows = self.library.hold_rows(state)
                if (detail and detail.get("nextTask") and self.snapshot and self.snapshot.get("pendingActions")
                        and self.edit and not self.composing and not retained):
                    # Preserve the observed queue for a first edit still in the autosave delay.
                    if not self.flush(timeout=0.025):
                        save_error = self.banner.get_text()
                self.state, self.snapshot = state, detail
                self.space_files.invalidate()
                self.task_files.invalidate()
                if waiting:
                    waiting.finish(proof)
                if self.inspector_open and not self.inspector.bound and self.project not in self.task_files.permitted():
                    self.close_inspector()
                if latest:
                    center = self.center_return
                    self.select(self.project, latest)
                    if center and self.task == latest:
                        self.center_return = True
                        self.header()
                    return
                if (self.project is not None and not self.scope_available(state, self.project)) or (
                    self.task and not detail
                ):
                    # Keep the original IDs. Only a deliberate navigation may change scope.
                    if self.edit or self.reader.origin:
                        self.generation += 1
                    self.edit = self.saved_selection = None
                    self.files = []
                    self.buf.set_text("")
                elif self.edit is None:
                    self.load_draft()
            else:
                self._refresh_lost()
                if waiting:
                    waiting.finish(None)
            if not value or not preserve_rows:
                self.sidebar()
            self.render()
            if save_error and self.edit:
                self.banner.set_text(save_error)
            if value and retained and self.edit is retained:
                self.restore_home_selection()
                self.flush(timeout=0.025)
            self.plan_actions.recovered()
            if value and added:
                self.use_added_project(*added)

        self.async_call(read, finish)
        return True

    def key(self, _event, key, _code, mods):
        if key not in (gdk.KEY_Return, gdk.KEY_KP_Enter) or self.composing:
            return False
        if mods & gtk.accelerator_get_default_mod_mask() == gdk.ModifierType.CONTROL_MASK:
            self.submit()
            return True
        return False

    def answer_action(self):
        t, state = self.snapshot or {}, self.state or {}
        offer = t.get("answerRecovery")
        if not (offer and offer.get("action") in ("resume", "retry") and self.edit
                and not self.busy and not self.closed and self.page == "task" and not self.temp
                and self.body.get_visible() and self.feed.get_visible() and not t.get("nextTask")
                and not t.get("archived") and not t.get("modelChanged") and not state.get("setup")
                and self.task == t["id"] and self.project == t["projectID"]
                and self.scope_available(state, self.project)):
            return None
        identity = self.generation, self.project, self.task, t["run"], offer["revision"]

        def invoke():
            if (self.closed or self.composing or self.busy or not self.snapshot or not self.edit
                    or self.page != "task" or self.temp or not self.feed.get_visible() or not self.body.get_visible()
                    or self.snapshot.get("answerRecovery") != offer
                    or identity != (self.generation, self.project, self.task, self.snapshot["run"], offer["revision"])
                    or not self.flush()):
                return
            req = dict(action="compose", mode="recoverAnswer", task=t["id"], projectID=t["projectID"],
                       run=t["run"], change=offer["action"], revision=offer["revision"],
                       confirmed=True, operationID=uid())
            self.mutate(lambda: self.call(**req))

        if offer["action"] == "resume":
            return tr("Continue", "继续"), "go-next", invoke
        return tr("Retry", "重试"), "view-refresh", invoke

    def sync_answer(self, *_):
        clear(self.answer_controls)
        action = self.answer_action()
        if action:
            title, icon, invoke = action
            self.answer_controls.append(button(title, invoke, icon))
        elif (self.snapshot or {}).get("answerManual") and self.feed.get_visible():
            self.answer_controls.append(label(tr(
                "Review the original message, files and actions before starting a new task.",
                "请核对原消息、附件和操作后再编辑新任务。"), "small", True))
        detail = self.snapshot or {}
        if (detail.get("notice") and detail.get("answer")
                and self.feed.get_visible() and self.body.get_visible()):
            self.answer_controls.append(label(tr("Excerpt only", "仅显示节选"), "small"))
        received = reading_panel.received_action(self, sys.modules[__name__])
        if received:
            title = (tr("View received text", "查看已收内容")
                     if detail.get("nextTask") or reading_panel.reply_limited(detail)
                     else tr("View full text", "查看全文"))
            self.answer_controls.append(button(title, received, "document-open"))
        self.answer_controls.set_visible(bool(self.answer_controls.get_first_child()))

    def sync_failed(self, *_):
        task, state = self.snapshot or {}, self.state or {}
        offer = task.get("failedPrompt")
        visible = bool(
            offer and self.task and self.task == task["id"] and self.project == task["projectID"]
            and task["status"] == "failed" and not task.get("nextTask") and not task.get("archived")
            and not task.get("modelChanged") and self.page == "task" and not self.temp
            and self.body.get_visible() and self.feed.get_visible() and not self.closed
        )
        self.failed_button.set_visible(visible)
        if not visible:
            self.failed_request = None
            return None
        enabled = bool(
            len(offer) == 64 and not self.busy and not self.composing and self.edit
            and not self.contents() and not self.files and not self.edit.get("files")
            and not self.edit["content"] and not state.get("setup") and not task.get("attachments")
            and self.scope_available(state, self.project) and task["taskMode"] in ("agent", "chat")
            and task["taskMode"] in self.task_modes()
            and any(row["id"] == self.task and row.get("run") == task["run"]
                    and row["projectID"] == self.project and row["status"] == "failed"
                    and not row.get("archived") for row in state["tasks"])
        )
        if not enabled:
            self.failed_request = None
        title = tr("Edit in New Task", "在新任务中编辑")
        if offer == "attachments":
            title = tr("Attachments can’t be restored. Start a new task.", "无法恢复原附件，请新建任务。")
        elif offer == "occupied":
            title = tr("Keep or clear the existing draft first.", "请先处理已有草稿或附件。")
        self.failed_button.set_tooltip_text(title)
        self.failed_button.set_sensitive(enabled and self.failed_request is None)
        if enabled:
            return (self.generation, self.project, self.task, task["run"], offer, state["modelBinding"],
                    self.edit["operationID"], self.edit["revision"])

    def edit_failed(self):
        from desktop_ops import edit_failed

        target = self.sync_failed()
        if not target or self.failed_request is not None:
            return
        detail = self.snapshot
        token = self.failed_request = object()
        self.failed_button.set_sensitive(False)

        def finish(current):
            if token is not self.failed_request:
                return
            self.failed_request = None
            if self.sync_failed() != target:
                return
            if current == detail:
                try:
                    home = edit_failed(Store(self.root), detail, target[-1])
                except sqlite3.OperationalError:
                    self.banner.set_text(tr("Couldn’t save the draft. Try again.", "暂时无法保存草稿，请重试。"))
                    return
                except (Reject, OSError, sqlite3.Error, ValueError):
                    pass
                else:
                    self._switch(self.project, None, False, home)
                    return
            self.banner.set_text(tr("Task or draft changed. Check before editing.",
                                    "任务或草稿已变化，请核对后再编辑。"))
            self.refresh()

        # No writes from the worker. Check the service's live model session,
        # then recheck the exact task and both draft revisions on the UI turn.
        self.async_call(lambda: self.call(action="compose", mode="read", task=detail["id"]), finish)

    def enable(self, *_):
        self.hint.set_visible(self.buf.get_char_count() == 0)
        # The draft can hold more than a single message. Count the exact text
        # sent to start, follow, enqueue or guide, including whitespace.
        content = self.contents()
        too_long = len(content.encode()) > 16384 and not self.goals.creating and not (self.snapshot or {}).get("goal")
        self.message_size_hint.set_visible(too_long)
        live = not self.task or self.snapshot and (self.snapshot["canStop"] or self.snapshot.get("follow"))
        self.send.set_sensitive(
            bool(
                self.state
                and self.scope_available(self.state, self.project)
                and (self.project is not None or not self.files)
                and (not self.task or not self.files or attachment_selection.allowed(self, self.project))
                and not self.state.get("setup")
                and self.current_task_mode() in self.task_modes()
                and not (self.snapshot or {}).get("recoveringAnswer")
                and not (self.snapshot or {}).get("goal")
                and (not self.goals.creating or self.goals.available())
                and self.edit
                and live
                and not self.busy
                and not self.composing
                and not too_long
                and content.strip()
            )
        )

    def preedit(self, _input, text):
        self.composing = bool(text)
        if self.snapshot and self.snapshot.get("failedPrompt"):
            self.sync_failed()
        self.enable()

    def fit_sidebar(self, shell):
        total = shell.get_width()
        if total <= 0 or not self.rail.get_visible():
            return
        # The titlebar is outside the paned. Include its one-pixel divider
        # and retain the chosen width if a small window temporarily limits it.
        current = self.rail_head.props.width_request
        requested = shell.get_position() + 1
        if requested != current:
            self.rail_width = max(190, min(320, requested))
        width = min(self.rail_width, max(190, total - 420))
        if current != width:
            self.rail_head.props.width_request = width
        if requested != width:
            shell.set_position(width - 1)

    def toggle(self):
        if self.rail.get_visible():
            self.show_panel.set_visible(True)
            self.show_panel.grab_focus()
        else:
            self.rail_head.set_visible(True)
            self.rail_head.get_last_child().grab_focus()
        self.rail.set_visible(not self.rail.get_visible())
        self.rail_head.set_visible(self.rail.get_visible())
        self.show_panel.set_visible(not self.rail.get_visible())

    def show_projects(self):
        if not self.rail.get_visible():
            self.toggle()
        self.search.set_text("")
        self.search.set_visible(True)
        self.search.grab_focus()

    def remember(self, *, selection=True):
        if self.page == "task":
            if (self.task and not self.earlier.remember() and not self.reader.origin
                    and not self.earlier.restore.pending):
                self.positions[self.task] = self.feed.get_vadjustment().get_value()
            if selection and self.edit:
                self.saved_selection = (self.edit["operationID"], self.edit["cursor"], self.edit["anchor"])

    def begin_temporary(self):
        if self.page != "task" or self.task or self.busy or self.temp or not self.flush():
            return
        if not self.state or not self.state.get("temporaryChat") or self.state.get("setup"):
            return
        from temporary_panel import TemporaryChat

        self.temp = TemporaryChat(self, sys.modules[__name__])
        self.pages.add_named(self.temp.page, "temporary")
        self.navigate("temporary")
        self.temp.input.grab_focus()

    def navigate(self, page):
        if self.busy or (self.copy_guard and self.copy_guard()) or not self.flush():
            return
        if page != "temporary" and self.temp:
            self.temp.discard()
        if page != self.page:
            self.accepted_refresh = None
            self.pending_return.request = None
            self.running.cancel()
            self.search_back = self.center_return = self.center_pending = self.draft_focus = None
            if self.center:
                self.cancel_lookup()
            self.plan_actions.awaiting = None
            if self.reader.origin:
                self.reader.close()
            if self.page == "files":
                self.space_files.leave()
            if self.page == "task" and self.inspector_open:
                self.close_inspector()
            self.remember()
        self.page = page
        if page == "files":
            self.space_files.resume()
        if self.center and page != "center":
            self.selection.reset()
        self.center = page == "center"
        self.pages.set_visible_child_name(page)
        self.sidebar()
        self.render()
        if page == "task":
            self.saved_selection = None
            if self.edit:
                self.buf.select_range(
                    self.buf.get_iter_at_offset(self.edit["cursor"]),
                    self.buf.get_iter_at_offset(self.edit["anchor"]),
                )
            self.restore_scroll()

    def restore_scroll(self):
        owner = task_inspector.owner(self)
        if not owner or self.reader.origin or self.earlier.origin:
            return
        position = self.positions.get(self.task)
        if position is None and not self.snapshot.get("history"):
            return

        def current():
            return task_inspector.owner(self) == owner and not self.reader.origin and not self.earlier.origin

        self.earlier.restore.schedule(self.feed, current, position)

    def open_space(self, project=None):
        if self.copy_guard and self.copy_guard():
            return
        self.space_files.activate(project)
        self.navigate("files")

    def open_tools(self):
        if not self.tools:
            from toolbox_panel import Catalog

            self.tools = Catalog(self, sys.modules[__name__])
            self.pages.add_named(self.tools.layout, "tools")
        self.navigate("tools")

    def creative(self):
        if self.busy or not self.flush():
            return
        if self.page != "creative":
            self.return_to = "task" if self.temp else self.page
        if not self.art:
            try:
                from PIL import Image, ImageDraw, ImageFont  # noqa: F401
                from creative_panel import Creative
            except (ImportError, OSError):
                dialog, body = self.modal(tr("Creative", "创意"), height=200)
                body.append(
                    label(
                        tr("Install python3-pil to open Creative.", "请安装 python3-pil 以使用创意。"), wrap=True
                    )
                )
                return
            self.art = Creative(self, sys.modules[__name__], embedded=True, on_close=self.exit_creative)
            self.pages.add_named(self.art.layout, "creative")
        self.navigate("creative")

    def exit_creative(self):
        panel, self.art = self.art, None
        if self.page == "creative":
            self.navigate(self.return_to)
        if panel:
            self.pages.remove(panel.layout)

    def remember_home_selection(self):
        if not self.task:
            self.remember_draft_selection()

    def remember_draft_selection(self):
        if self.edit and not self.saved_selection and self.buf.get_has_selection():
            row = self.draft_values()
            self.home_selection = (self.generation, row["operationID"], row["cursor"], row["anchor"])

    def draft_window_focus(self, *_):
        # Another window taking the X11 primary selection must not autosave
        # a collapsed cursor over the revision it has just opened.
        if (not self.closed and not self.win.is_active() and self.page == "task"
                and not self.temp and not self.draft_editor):
            self.remember_draft_selection()

    def home_focus(self, *_):
        if self.input.has_focus():
            self.restore_home_selection()

    def restore_home_selection(self):
        mark, self.home_selection = self.home_selection, None
        if (mark and self.edit and mark[:2] == (self.generation, self.edit["operationID"])
                and not self.buf.get_has_selection()):
            self.buf.select_range(self.buf.get_iter_at_offset(mark[2]), self.buf.get_iter_at_offset(mark[3]))

    def close_inspector(self):
        home = self.inspector_open and not self.task and self.page == "task" and self.edit
        self.restore_home_selection()
        self.pending_return.request = None
        self.pending_return.clear()
        self.inspector.reset()
        self.inspector_open = False
        self.task_files.reset()
        self.layout_key = None
        if home:
            generation = self.generation

            def return_focus(*_):
                if (not self.closed and self.page == "task" and not self.inspector_open and self.edit is home
                        and self.generation == generation and self.input.get_mapped() and self.inspector.allowed()):
                    self.input.grab_focus()
                return False

            self.input.add_tick_callback(return_focus)

    def focus_task_draft(self):
        if (task_inspector.owner(self) and not self.inspector_open and not self.reader.origin
                and self.edit and self.input.get_editable() and self.inspector.allowed()):
            self.body.set_visible(True)
            self.input.grab_focus()

    def hide_inspector(self):
        # Only explicit dismissal returns to typing. Invalidation, page changes
        # and opening another inspector must not move keyboard focus.
        if not self.inspector_open:
            return
        bound = self.inspector.bound
        # Ctrl+Alt+0 may close the file pane while the user is typing on the left.
        focus = self.win.get_focus() if self.body.get_visible() else None
        keep_focus = focus and focus.is_ancestor(self.body)
        saved = self.saved_selection if self.inspector.browser and self.task else None
        self.close_inspector()
        if keep_focus or (bound and bound != task_inspector.owner(self)):
            return
        if self.reader.origin and self.reader.current() and self.inspector.allowed():
            self.body.set_visible(True)
            self.reader.entry.grab_focus()
        else:
            self.focus_task_draft()
            if saved and saved[1] != saved[2]:
                self.check_return_selection(bound, saved)

    def check_return_selection(self, bound, saved):
        # X11 can deliver a stale PRIMARY loss after the browser is unmapped.
        # Don't move focus or touch a selection the user has already changed.
        def check():
            if (not self.closed and not self.inspector_open and not self.reader.origin
                    and not self.composing and self.input.has_focus() and self.input.get_editable()
                    and self.edit and self.edit["operationID"] == saved[0]
                    and bound == task_inspector.owner(self) and not self.buf.get_has_selection()
                    and self.buf.get_iter_at_mark(self.buf.get_insert()).get_offset() == saved[1]):
                self.buf.select_range(self.buf.get_iter_at_offset(saved[1]), self.buf.get_iter_at_offset(saved[2]))
            return False

        glib.idle_add(check, priority=glib.PRIORITY_LOW)

    def toggle_inspector(self):
        if self.page != "task" or not self.inspector.allowed() or not self.flush():
            return
        if self.inspector_open and not self.inspector.bound:
            self.hide_inspector()
        elif self.task is None:
            key = task_inspector.route(self)
            if not isinstance(key, task_inspector.Home):
                return
            if self.project is None:
                if self.task_files.permitted():
                    self.pick_project(inspect=True)
            elif self.project in self.task_files.permitted():
                self.open_home_files(key, self.project)
        elif self.project in self.task_files.permitted():
            self.close_inspector()
            self.inspector.stack.set_visible_child_name("files")
            self.inspector_open = True
            self.task_files.activate(self.project)

    def back_to_page(self):
        if self.page=="creative" and self.art:
            if self.art.pending:
                return
            if self.art.current or self.art.trash:
                self.art.show_list()
            else:
                self.art.leave()
        elif self.page == "task":
            if self.inspector_open:
                if self.inspector.browser:
                    self.inspector.browser.dismiss()
                else:
                    self.hide_inspector()
            elif self.search_back:
                self.library.search_return()
            elif self.center_return:
                self.navigate("center")
        else:
            self.navigate("task")

    def space_root(self, name):
        self.root_button.get_child().get_last_child().set_text(name or tr("Choose a project", "选择项目"))

    def header(self):
        self.pending_return.prune()
        self.running.sync()
        self.recovery.sync()
        task = self.page == "task"
        space = self.page in ("files", "tools")
        self.sections.set_visible(space)
        self.root_button.set_visible(self.page == "files")
        self.title.set_visible(not space)
        self.back.set_visible(bool(task and (self.compact_detail or self.center_return or self.search_back) or self.page=="creative"))
        state = self.state or {}
        self.temporary_button.set_visible(bool(
            task and not self.task and not self.compact_detail and state.get("temporaryChat") is True
        ))
        self.temporary_button.set_sensitive(bool(state and not self.busy and not state.get("setup")))
        if self.temp:
            self.title.set_text(tr("Temporary Chat", "临时聊天"))
            self.temp.enable()
        self.inspector.sync()
        self.subtitle.set_visible(False)
        self.more.set_visible(
            bool(
                task
                and not self.compact_detail
                and self.snapshot
                and self.state
                and any(v["thread"] == self.snapshot["thread"] and "metadata" in v for v in self.state["tasks"])
            )
        )
        if task and self.task and not self.compact_detail:
            p = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.project), None)
            if p:
                self.subtitle.set_text(self.project_name(p))
                self.subtitle.set_visible(True)
        if self.page == "creative":
            self.title.set_text(tr("Creative", "创意模式"))
        for b, selected in ((self.files_tab, self.page == "files"), (self.tools_tab, self.page == "tools")):
            (b.add_css_class if selected else b.remove_css_class)("selected")

    def current_menu(self):
        if self.snapshot and self.state:
            task = next((t for t in self.state["tasks"] if t["thread"] == self.snapshot["thread"]), None)
            if task:
                self.library.menu(self.more, task=task)

    def thread_row(self, t, indent=0):
        row = box(margin_start=indent)
        active = t["id"] == self.task or self.snapshot and self.snapshot.get("thread") == t["thread"]
        item = button(
            " ".join(t["title"].split()),
            lambda: self.select(t["projectID"], t["id"]),
            "view-pin" if t["pinned"] else None,
            "selected" if active and self.page == "task" else None,
        )
        item.set_hexpand(True)
        row.append(item)
        self.row_actions(row, t)
        return row

    def row_actions(self, row, task, *, overview=False):
        # Only the current authorized head has a menu. Never infer a target
        # from a search excerpt, the open conversation, or the row's title.
        if not task or "metadata" not in task or (overview and self.selection.editing):
            return
        more = self.actions_button(task=task)
        row.append(more)
        if self.center and not overview:
            from gi.repository import GObject

            flags = GObject.BindingFlags.SYNC_CREATE | GObject.BindingFlags.INVERT_BOOLEAN
            self.selection.done.bind_property("visible", more, "sensitive", flags)

        self.context_menu(row, more)

    def context_menu(self, row, more):
        def open_menu():
            if not self.library.popup and more.get_mapped() and more.is_sensitive() and not self.busy:
                more.emit("clicked")

        def pressed(gesture, count, x, y):
            gesture.set_state(gtk.EventSequenceState.CLAIMED)
            if count == 1:
                open_menu()

        def keyboard(_, key, code, mods):
            if key == gdk.KEY_Menu or (key == gdk.KEY_F10 and mods & gdk.ModifierType.SHIFT_MASK):
                open_menu()
                return True
            return False

        right = gtk.GestureClick(button=3)
        right.connect("pressed", pressed)
        keys = gtk.EventControllerKey()
        keys.connect("key-pressed", keyboard)
        for controller in (right, keys):
            controller.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
            row.add_controller(controller)

    def actions_button(self, **target):
        item = button(tr("More", "更多"), None, "view-more", only=True)
        item.connect("clicked", lambda anchor: self.library.menu(anchor, **target))
        item.add_css_class("small-action")
        return item

    def project_name(self, p):
        same = [i for i in self.state["projects"] if i["name"] == p["name"] and i["id"] != p["id"]]
        if not same:
            return p["name"]
        folder = Path(p["folder"])
        for depth in range(1, len(folder.parts) + 1):
            if all(Path(i["folder"]).parts[-depth:] != folder.parts[-depth:] for i in same):
                return p["name"] + " · " + str(Path(*folder.parts[-depth:]))
        return p["name"] + " · " + p["id"][:8]

    def task_modes(self):
        declared = (self.state or {}).get("taskModes", ["agent"])
        return [key for key in self.mode_names if key in declared]

    def current_task_mode(self):
        return (self.snapshot or {}).get("taskMode",self.task_mode)

    def effort(self):
        state, task = self.state or {}, self.snapshot or {}
        offer = state.get("reasoning")
        if (not offer or state.get("setup") or not self.edit or self.temp or self.goals.creating
                or self.task and ("nativeEffort" not in task or task.get("recoveringAnswer"))):
            return None
        chat = self.current_task_mode() == "chat"
        choices = [key for key in offer["options"] if chat or key != "fast"]
        if not choices:
            return None
        current = offer["choice"]
        if chat:
            override = self.edit.get("chatChoice", {})
            current = (override["value"] if override.get("binding") == state["modelBinding"]
                       else task.get("nativeEffort", "automatic"))
        return (current if current in choices else "automatic", ["automatic", *choices])

    def choose_effort(self):
        if self.busy or self.composing or not self.effort() or not self.flush():
            return
        owner = self.generation, self.project, self.task, self.edit["revision"]
        mode = self.current_task_mode()
        offer, binding = self.state["reasoning"], self.state["modelBinding"]
        run = (self.snapshot or {}).get("run")
        current, choices = self.effort()
        dialog, col = self.modal(tr("Reasoning effort", "思考强度"), width=365, height=410)
        col.append(label(tr("This conversation", "当前会话") if mode == "chat"
                         else tr("For this model", "当前模型"), "small", True))

        def choose(key):
            if (not dialog.get_visible() or self.busy or not self.edit or not self.state
                    or owner != (self.generation, self.project, self.task, self.edit["revision"])
                    or self.state.get("modelBinding") != binding or self.state.get("reasoning") != offer
                    or (self.snapshot or {}).get("run") != run or not self.effort()
                    or self.current_task_mode() != mode or key == current):
                dialog.close()
                return
            self.busy = True
            self.generation += 1
            version = self.generation
            dialog.set_sensitive(False)
            req = dict(action="compose", mode="reasoning", task=self.task, run=run, projectID=self.project,
                       modelBinding=binding, taskMode=mode, reasoningEffort=key,
                       revision=self.edit["revision"] if mode == "chat" else offer["revision"])

            def finish(reply):
                self.busy = False
                dialog.close()
                if (version != self.generation or not self.edit or not self.state
                        or self.state.get("modelBinding") != binding
                        or owner[1:] != (self.project, self.task, self.edit["revision"])):
                    return
                if reply:
                    if mode == "chat":
                        self.edit.update(reply)
                        self.persisted_operation = reply["operationID"]
                    else:
                        self.state["reasoning"] = reply
                        self.edit["operationID"] = uid()
                        self.flush()
                self.render()
                if not reply:
                    self.banner.set_text(tr("Couldn’t save. Check the model and try again.", "未保存，请核对模型后重试。"))
                self.refresh()

            self.async_call(lambda: self.call(**req), finish)

        for option in choices:
            col.append(button(self.effort_title(option), lambda key=option: choose(key),
                              "object-select" if option == current else None,
                              "selected" if option == current else None))

    @staticmethod
    def effort_title(key):
        return {"automatic": tr("Auto", "自动"), "fast": tr("Fast", "快速"),
                "low": tr("Low", "低"), "medium": tr("Medium", "中"),
                "high": tr("High", "高"), "maximum": tr("Maximum", "最高")}[key]

    def choose_task_mode(self):
        if self.task or self.busy or not self.edit or not self.flush():
            return
        generation = self.generation
        offer = self.goals.available()
        dialog,col = self.modal(tr("Mode","模式"),width=405,height=455 if offer else 355)

        def choose(mode):
            if (generation != self.generation or self.task or not self.edit or self.busy or not dialog.get_visible()
                    or (not self.goals.available() if mode == "goal" else mode not in self.task_modes())):
                dialog.close()
                return
            if mode != self.task_mode or self.goals.creating:
                self.access_ticket = (None, None)
            self.goals.creating = mode == "goal"
            if not self.goals.creating and mode != self.task_mode:
                self.task_mode = mode
                self.edit["operationID"] = uid()
                self.flush()
            self.render()
            dialog.close()

        hints = {
            "agent": tr("Use a private task folder. Changes need approval.", "使用独立任务目录，写入需审批。")
            if self.ordinary() and (self.state or {}).get("privateFiles") else tr("Text only. No files or commands.", "仅文字，不访问文件或执行命令。")
            if self.ordinary() else tr("Work within project permissions.", "按项目权限执行任务。"),
            "chat": tr("Answer questions. Read only.","回答问题，只读。"),
            "plan": tr("Investigate and propose steps without executing them.","只读调查并提出计划，不执行。"),
        }
        options = {k: self.mode_names[k] for k in self.task_modes()}
        if offer:
            options["goal"] = tr("Goal", "目标")
            hints["goal"] = tr("Run a cycle and review the result against your criteria.", "执行一轮，按条件验收结果。")
        active = "goal" if self.goals.creating else self.task_mode
        for mode, title in options.items():
            col.append(button(title, lambda key=mode: choose(key),
                              "object-select" if mode == active else None,
                              "selected" if mode == active else None))
            col.append(label(hints[mode],"small",True))

    def policy_details(self):
        dialog, items = self.modal(tr("Permissions", "权限"), height=465, width=440)
        p = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.project), None)
        if p:
            items.append(label(self.project_name(p), "title"))
        if self.ordinary():
            items.append(label(tr("No project", "无项目"), "title"))
            private = (self.snapshot or {}).get("privateFolder")
            if private or (not self.task and self.current_task_mode() == "agent" and self.state.get("privateFiles")):
                items.append(label(tr("Private folder. Changes require approval. Commands are off.",
                                      "独立任务目录，写入需审批，不执行命令。"), wrap=True))
                if private:
                    folder = Path(self.root) / "PrivateTasks" / uid(private)
                    items.append(label(str(folder), "small", True, selectable=True))
                    if folder.is_dir() and folder.resolve() == folder:
                        items.append(button(tr("Open task files", "打开任务文件"),
                                            lambda: gio.AppInfo.launch_default_for_uri(folder.as_uri(), None), "folder-open"))
            else:
                items.append(label(tr("Saved in history. No files or commands.", "保留在历史中，不访问文件或执行命令。"), wrap=True))
            return
        if not p:
            items.append(
                label(tr("Choose a project to check its permissions.", "选择项目后可查看权限。"), wrap=True)
            )
            items.append(
                button(tr("Choose a project", "选择项目"), lambda: (dialog.close(), self.pick_project()), "folder")
            )
            return
        items.append(label(p["folder"], "small", True, selectable=True))
        items.append(
            label(
                tr("Read-only. No file changes or commands.","只读，不修改文件或执行命令。")
                if p["files"] and self.current_task_mode()!="agent" else
                tr("File changes require approval.", "文件变更需审批。")
                if p and p["files"]
                else tr("Text tasks only. No file or shell access.", "仅文字任务，不能访问文件或终端。"),
                wrap=True,
            )
        )
        if p["files"] and self.current_task_mode() == "agent" and not self.temp and not self.goals.creating:
            access_panel.mount(self, sys.modules[__name__], dialog, items)
        items.append(
            button(tr("Workbench projects", "工作台项目"), lambda: (dialog.close(), self.settings(2)), "folder")
        )

    def choose_attachment(self):
        if (not self.state or self.busy or self.composing or self.temp
                or (self.task and not attachment_selection.allowed(self, self.project))):
            return
        if not self.project:
            self.pick_project(attach=True)
            return
        for p in self.state["projects"]:
            if p["id"] == self.project and p["files"]:
                self.attachments(p)

    def open_home_files(self, key, target, *, prepared_root=None):
        if (key != task_inspector.route(self) or not isinstance(key, task_inspector.Home)
                or not self.inspector.allowed() or target not in self.task_files.permitted()
                or not self.flush(timeout=0.05)):
            return
        try:
            if self.project != target:
                if not prepared_root or prepared_root["selection"][:2] != (target, ""):
                    raise Reject("notShared")
                if self.draft_owner(Store(self.root)) != self.draft_source:
                    raise Reject("notShared")
            row = task_inspector.home_files(self.root, key, target, self.edit)
        except task_inspector.ERRORS:
            self.banner.set_text(tr("Check the draft and project access.", "请核对草稿和项目权限。"))
            return
        if self.project != target:
            self._switch(target, None, False, prepared_home=row)
        self.close_inspector()
        self.remember_home_selection()
        self.inspector.stack.set_visible_child_name("files")
        self.inspector_open = True
        self.task_files.activate(target, prepared_root=prepared_root)

    def pick_project(self, attach=False, *, inspect=False):
        if self.busy or not self.state or not self.flush():
            return
        if self.task:
            if not attach and self.project in self.task_files.permitted() and (
                not self.inspector_open or self.inspector.bound
            ):
                self.toggle_inspector()
            return
        origin = task_inspector.route(self) if inspect else None
        original = self.edit["operationID"] if inspect else None
        dialog, col = self.modal(tr("Choose a project", "选择项目"), height=380)

        if inspect:
            status = label("", "small", True, visible=False)
            col.prepend(status)

            def return_to_editor(*_):
                if (not self.closed and self.edit and not self.inspector_open
                        and self.edit["operationID"] == original and origin == task_inspector.route(self)
                        and self.input.get_mapped() and not self.composing and not self.busy):
                    self.input.grab_focus()

            dialog.connect("unrealize", return_to_editor)
            route_watch = self.pages.connect("notify::visible-child", lambda *_: dialog.close())
            dialog.connect("unrealize", lambda *_: self.pages.disconnect(route_watch))

        def choose(pid):
            if not dialog.get_visible():
                return
            if inspect:
                if not col.get_sensitive():
                    return
                # A failed first directory read must not bind the personal draft
                # or expose a project's saved attachments. Escape still cancels.
                def current():
                    return (dialog.get_visible() and origin == task_inspector.route(self)
                            and self.edit and self.edit["operationID"] == original
                            and pid in self.task_files.permitted())

                if not current():
                    dialog.close()
                    return
                col.set_sensitive(False)
                status.set_text(tr("Opening folder…", "正在打开文件夹…"))
                status.set_visible(True)
                saved = self.edit.copy()

                def load():
                    task_inspector.home_files(self.root, origin, pid, saved)
                    return self.task_files.read_folder(pid, "", scoped=True)

                def ready(reply):
                    if not dialog.get_visible():
                        return
                    if not current():
                        dialog.close()
                        return
                    if not reply:
                        col.set_sensitive(True)
                        status.set_text(tr("Folder unavailable. Check project access.",
                                           "无法打开文件夹，请检查项目权限。"))
                        return
                    dialog.close()
                    self.open_home_files(origin, pid, prepared_root=reply)

                self.async_call(load, ready)
                return
            dialog.close()
            self.select(pid)
            if attach and self.project == pid:
                self.choose_attachment()

        if not attach and self.project is not None and self.scope_available(self.state, None):
            col.append(button(tr("No project", "无项目"), lambda: choose(None), "dialog-information"))
        projects = [p for p in self.state["projects"] if not (attach or inspect) or p["files"]]
        if attach and not projects:
            col.append(label(tr("No projects allow file access.", "暂无允许访问文件的项目。"), wrap=True))
        for p in projects:
            col.append(button(self.project_name(p), lambda pid=p["id"]: choose(pid), "folder"))
            col.append(label(p["folder"], "small", True))

        if not (attach or inspect):
            col.append(
                button(tr("Add project", "添加项目"), lambda: (dialog.close(), self.add_project(for_task=True)), "folder-new")
            )

    def expand(self, project):
        self.expanded.symmetric_difference_update({project})
        self.sidebar()

    def sidebar(self):
        self.library.dismiss()
        clear(self.nav)
        for item, active in (
            (self.new, self.page == "task" and not self.task),
            (self.center_button, self.center),
            (self.space_button, self.page in ("files", "tools")),
            (self.art_button, self.page == "creative"),
        ):
            (item.add_css_class if active else item.remove_css_class)("active")
        if self.center:
            self.show_overview()
        q = self.search.get_text().casefold()
        if not self.state:
            return
        header = box()
        header.append(label(tr("Projects", "工作区"), "section", hexpand=True))
        header.append(button(tr("Add project", "添加项目"), self.add_project, "list-add", only=True))
        self.nav.append(header)
        recent = sorted(
            (t for t in self.state["tasks"] if not t.get("archived")), key=lambda t: not t.get("pinned")
        )
        for p in self.state["projects"]:
            pid = p["id"]
            title = self.project_name(p)
            tasks = [r for r in recent if r["projectID"] == pid and q in r["title"].casefold()]
            if q and q not in title.casefold() and not tasks:
                continue
            row = box()
            show = pid in self.expanded or bool(q)
            arrow = button(
                tr("Collapse", "收起") if show else tr("Expand", "展开"),
                lambda k=pid: self.expand(k),
                "pan-down" if show else "pan-end",
                only=True,
            )
            row.append(arrow)
            item = button(
                title,
                lambda k=pid: self.recovery.new(k),
                style="selected" if pid == self.project and self.page == "task" and not self.task else None,
            )
            if title != p["name"]:
                names = box(True, 2)
                names.append(label(p["name"]))
                detail = label(title[len(p["name"]) + 3 :], "small")
                detail.set_ellipsize(pango.EllipsizeMode.MIDDLE)
                names.append(detail)
                item.set_child(names)
            item.set_hexpand(True)
            item.set_tooltip_text(p["folder"])
            row.append(item)
            row.append(button(tr("New task", "新建任务"), lambda k=pid: self.recovery.new(k), "list-add", only=True))
            more = self.actions_button(project=p)
            row.append(more)
            self.context_menu(row, more)
            self.nav.append(row)
            if show:
                for t in tasks:
                    self.nav.append(self.thread_row(t, 16))
        recent = [t for t in recent if t["projectID"] is None and q in t["title"].casefold()]
        if recent and self.scope_available(self.state, None):
            self.nav.append(label(tr("Conversations", "会话"), "section"))
            for t in recent:
                self.nav.append(self.thread_row(t))

    def show_center(self, scope=None):
        if self.busy or not self.flush():
            return
        self.selection.reset()
        self.selection.status.set_selected(0)
        self.center_scope = scope
        self.center_position = self.center_key = None
        self.center_pages.clear()
        self.archived = False
        self.center_find.set_text("")
        self.search.set_text("")
        self.navigate("center")
        self.refresh()

    def filter_center(self,archived):
        self.archived=archived
        self.show_overview()

    @staticmethod
    def center_row_key(row):
        return tuple(row.get(k) for k in ("projectID", "thread", "id", "run", "metadata"))

    def center_scrolled(self):
        # The user can scroll even while a new search result is pending.
        self.center_position = None

    def center_bookmark(self, task=None, *, removing=()):
        offset = self.overview_scroll.get_vadjustment().get_value()
        # A return follows the opened row. A refresh follows the first visible row.
        selected = self.center_row_key(task) if task is not None else None
        previous = None
        for target, entry in self.center_rows:
            if target[2] in removing or (selected is not None and target != selected):
                continue
            point = entry.translate_coordinates(self.overview, 0, 0)
            if point is None:
                continue
            if task is None and point[1] + entry.get_height() <= offset:
                if removing:
                    previous = target, offset - point[1]
                continue
            return target, offset - point[1]
        return previous

    def cancel_lookup(self, *_):
        self.lookup += 1
        self.center_rows = ()
        if self.center:
            clear(self.overview)

    def center_current(self, version):
        return (not self.closed and self.center and self.lookup == version
                and self.selection.scope[3] == self.center_find.get_text().strip())

    def open_center_row(self, task, version):
        if not self.center_current(version) or self.busy:
            return
        if self.selection.editing:
            self.selection.open(task, None)
            return
        if self.archived or task["archived"]:
            return
        query = self.center_find.get_text().strip()

        def checked(ok):
            if not self.center_current(version) or self.busy or self.selection.editing:
                return
            if not ok:
                self.selection.tell(tr("Task changed or unavailable.", "任务已变更或不可用。"))
                self.refresh()
                return
            # A search hit pins the referenced turn. A normal center row opens
            # the live conversation, just like the sidebar.
            history = bool(task.get("match"))
            position = self.center_bookmark(task)
            self.select(task["projectID"], task["id"], history=history)
            if self.page != "task" or self.project != task["projectID"] or self.task != task["id"]:
                return
            self.reading_history = history
            self.center_return = True
            self.center_position = position
            self.header()
            if history:
                self.center_pending = (task, query)
                self.locate_center_hit()
            else:
                self.request_draft_focus(task)

        self.async_call(lambda: local_reading.center_current(self.root, task), checked)

    def request_draft_focus(self, row):
        if self.edit and (row.get("activeHere") or self.contents() or self.files):
            self.draft_focus = (row, self.generation, self.edit["operationID"], self.win.get_focus())
            self.restore_draft_focus()

    def restore_draft_focus(self):
        if self.draft_focus and self.snapshot:
            row, generation, operation, focus = self.draft_focus
            self.draft_focus = None
            if (self.page != "task" or generation != self.generation or not self.edit
                    or not local_reading.same_head(row, self.snapshot)):
                return
            # A running-task shortcut pins the clicked run until it actually
            # opens. Only a confirmed live arrival can then follow queued turns.
            if row.get("activeHere"):
                if (self.snapshot["status"] != row["status"]
                        or (self.snapshot.get("pendingID") or self.snapshot["run"]) != row["activeHere"]
                        or not any(active_return.identity(t) == active_return.identity(row)
                                   for t in (self.state or {}).get("tasks", []))):
                    return
                self.reading_history = False
            if (operation == self.edit["operationID"] and self.win.get_focus() == focus
                    and (self.contents() or self.files)):
                self.focus_task_draft()

    def locate_center_hit(self):
        if self.center_pending and self.page == "task" and self.snapshot:
            item, query = self.center_pending
            self.center_pending = None
            if local_reading.same_head(item, self.snapshot) and not self.reader.origin:
                self.reader.show(query, item["match"], center=item)

    def show_overview(self, *, removed=()):
        adj = self.overview_scroll.get_vadjustment()
        # Clearing the list for an asynchronous lookup collapses its scroll range.
        if self.center_position is None and adj.get_value() > 0:
            self.center_position = self.center_bookmark()
        self.cancel_lookup()
        self.selection.start()
        version = self.lookup
        for index, b in enumerate(self.filters):
            (b.add_css_class if index == self.archived else b.remove_css_class)("selected")
        if not self.state:
            self.center_position = None
            self.selection.finish()
            return
        query = self.center_find.get_text().strip()
        names = {p["id"]: self.project_name(p) for p in self.state["projects"]
                 if not self.center_scope or self.center_scope == p["id"]}
        if self.center_scope is None and self.scope_available(self.state, None):
            names[None] = tr("No project", "无项目")
        key = (self.selection.scope, local_reading.search_scope(self.state["projects"], names, query))
        if key != self.center_key:
            self.center_key = key
            self.center_pages.clear()
            self.center_position = None
            adj.set_value(0)
        if not query and len(self.state["tasks"]) < 100 and not self.center_pages:
            # The snapshot can still include archived rows until the next refresh.
            self.render_overview([t for t in self.state["tasks"] if t["id"] not in removed], version)
            return
        cursor = self.center_pages[-1] if self.center_pages else None
        archived, status = self.archived, self.selection.key
        if len(query) > 256:
            self.overview.append(label(tr("Use up to 256 characters.", "请输入不超过 256 个字符。"), "small"))
            self.selection.finish()
            return
        self.overview.append(label(tr("Searching…", "正在查找…"), "small"))

        def show(data):
            if removed and cursor:
                self.refresh()
            if not self.center_current(version):
                return
            # Only a confirmed local action can empty the last page and take us back.
            if (removed and cursor and data and not data["hits"]
                    and not data["following"] and not data["skipped"]):
                self.center_pages.pop()
                self.center_position = None
                adj.set_value(0)
                self.show_overview()
                return
            clear(self.overview)
            if not data:
                self.center_position = None
                self.selection.finish()
                self.overview.append(label(tr("Search unavailable", "无法搜索"), "small"))
            else:
                self.render_overview(data["hits"], version, paged=bool(cursor or data["following"]))
                if data["skipped"]:
                    self.overview.append(label(tr("Some conversations couldn’t be searched.", "部分会话无法搜索。"), "small"))
            following = data and data["following"]
            if cursor or following:
                def flip(forward):
                    if self.center_current(version) and not self.busy:
                        self.selection.reset()
                        if forward:
                            self.center_pages.append(following)
                        else:
                            self.center_pages.pop()
                        self.center_position = None
                        adj.set_value(0)
                        self.show_overview()
                pages = box(spacing=6, halign=gtk.Align.CENTER)
                if cursor:
                    pages.append(button(tr("Previous", "上一页"), lambda: flip(False), "go-previous"))
                if following:
                    pages.append(button(tr("Next", "下一页"), lambda: flip(True), "go-next"))
                self.overview.append(pages)

        self.async_call(lambda: local_reading.center_page(
            self.root, names, archived, status, query, cursor,
            lambda: not self.closed and self.center and self.lookup == version,
        ), show)

    def render_overview(self, tasks, version, *, paged=False):
        groups = {
            "pending": tr("Needs attention", "待处理"),
            "review": tr("Review needed", "需核对"),
            "running": tr("Running", "执行中"),
            "done": tr("Recently completed", "最近完成"),
            "cancelled": tr("Cancelled", "已取消"),
            "archived": tr("Archived", "已归档"),
        }
        labels = dict(
            approval=tr("Review change", "审批变更"),
            question=tr("Answer", "回答问题"),
            queued=tr("Queued", "排队中"),
            running=tr("Running", "执行中"),
            cancelled=tr("Cancelled", "已取消"),
            completed=tr("Completed", "已完成"),
            interrupted=tr("Interrupted", "已中断"),
            failed=tr("Failed", "失败"),
            stopping=tr("Stopping", "停止中"),
            waiting=tr("Waiting", "等待中"),
        )
        grouped = {key: [] for key in groups}
        q = self.center_find.get_text().strip()
        projects = {p["id"]: p for p in self.state["projects"]}
        for t in tasks:
            if bool(t.get("archived"))!=self.archived:
                continue
            if self.center_scope and t["projectID"] != self.center_scope:
                continue
            pid = t["projectID"]
            if not self.scope_available(self.state, pid):
                continue
            name = self.project_name(projects[pid]) if pid is not None else tr("No project", "无项目")
            status = t.get("pending") or ("stopping" if t.get("stopping") else t["status"])
            group = task_selection.category(t)
            if self.selection.key and group != self.selection.key:
                continue
            if self.archived:
                group = "archived"
            caption = goal_panel.state_name(tr, t.get("goalState")) if not t.get("pending") else ""
            grouped[group].append((t, name, caption or labels[status]))
        self.center_rows = []
        for key, rows in grouped.items():
            if not rows:
                continue
            self.overview.append(label(groups[key], "section"))
            card = box(True, 1)
            card.add_css_class("overview-group")
            self.overview.append(card)
            for task, project, status in rows:
                title = " ".join(local_reading.visible(task["title"]).split()) or tr("Conversation", "会话")
                entry = button(title, lambda t=task: self.open_center_row(t, version), style="overview-item")
                line = box(spacing=12)
                text = box(True, 4, hexpand=True)
                text.append(label(title))
                project_label = label(project, "small")
                project_label.set_tooltip_text(project)
                text.append(project_label)
                excerpt = task.get("excerpt", "")
                if excerpt:
                    text.append(label(excerpt, "small", wrap=True))
                line.append(text)
                line.append(label(status, "small"))
                if not self.selection.editing and not self.archived:
                    line.append(gtk.Image.new_from_icon_name("go-next-symbolic"))
                entry.set_child(line)
                entry.update_property([gtk.AccessibleProperty.LABEL], [" · ".join(filter(None, (title, project, status, excerpt)))])
                actions = box()
                entry.set_hexpand(True)
                actions.append(entry)
                self.center_rows.append((self.center_row_key(task), entry))
                self.selection.add(actions, entry, task, title + " · " + project)
                if self.archived and not self.selection.editing:
                    def restore(t=task):
                        if self.center_current(version):
                            self.selection.organize_one(t)
                    restore_button = button(tr("Restore", "恢复"), restore)
                    restore_button.set_sensitive(bool(task_selection.snapshot(task)))
                    actions.append(restore_button)
                self.row_actions(actions, task, overview=True)
                card.append(actions)
        self.selection.finish()
        if self.center_position:
            target, offset = self.center_position
            self.center_position = None
            for key, entry in self.center_rows:
                if key == target:
                    def position():
                        point = entry.translate_coordinates(self.overview, 0, 0)
                        return point[1] + offset if point else 0
                    self.center_restore.schedule(self.overview_scroll, lambda: self.center_current(version), position)
                    break
        if not any(grouped.values()):
            if paged:
                self.overview.append(label(tr("No matches on this page", "本页没有匹配的任务"), "section"))
                return
            if self.selection.key or q:
                self.overview.append(label(tr("No matching tasks","没有匹配的任务"),"section"))
                return
            self.overview.append(label(tr("No archived tasks","暂无归档任务") if self.archived else tr("No tasks yet","暂无任务"),"section"))
            scope = self.center_scope
            if not self.archived and (scope is None or self.scope_available(self.state, scope)):
                def create():
                    if self.center_current(version) and self.center_scope == scope and not self.archived:
                        self.recovery.new(scope)

                self.overview.append(button(tr("New task", "新建任务"), create, "document-new"))

    def select(self, project, task=None, *, history=False):
        # A full-turn lookup may finish after composition starts in the current draft.
        if task is not None and self.page == "task" and self.composing:
            return
        if project and task is None and (not self.state or not self.scope_available(self.state, project)):
            return
        if self.busy or (self.copy_guard and self.copy_guard()) or not self.flush():
            return
        self._switch(project, task, history)

    def _switch(self, project, task, history, prepared_home=None):
        if getattr(self, "running", None):
            self.running.cancel()
        self.search_back = self.center_return = self.center_pending = self.draft_focus = None
        self.center_position = None
        if self.page == "center":
            self.cancel_lookup()
        if self.temp:
            self.temp.discard()
        if (project, task) == (self.project, self.task) and self.page != "task":
            # Reuse the hidden draft, but reveal its project just like a fresh selection.
            if project and task is None:
                self.expanded.add(project)
            self.navigate("task")
            if self.page == "task" and task is None:
                self.input.grab_focus()
            return
        if self.page == "files":
            self.space_files.leave()
        if self.reader.origin:
            self.reader.close()
        self.remember()
        self.saved_selection = None
        self.close_inspector()
        self.generation += 1
        self.page = "task"
        self.pages.set_visible_child_name("task")
        self.selection.reset()
        self.center = False
        if task or self.task or project is None:
            self.goals.creating = False
        self.accepted_refresh = None
        self.project, self.task, self.snapshot = project, task, None
        self.reading_history = history
        if project:
            self.expanded.add(project)
        self.composing = False
        self.load_draft(prepared_home=prepared_home)
        self.sidebar()
        self.render()
        if not task:
            self.input.grab_focus()
        self.refresh()

    def editor(self):
        def owner():
            return self.generation, self.project, self.task, (self.snapshot or {}).get("run")

        original = owner()

        def current():
            return (not self.closed and self.page == "task" and not self.temp and self.edit
                    and original == owner() and self.input.get_editable())

        if self.draft_editor or not current() or not self.inspector.allowed():
            return
        focus = self.win.get_focus()
        # Both views edit the same buffer. Adopt any range protected from X11
        # PRIMARY once, then let the expanded editor move the cursor freely.
        if self.home_selection or self.saved_selection:
            row = self.draft_values()
            self.home_selection = self.saved_selection = None
            self.buf.select_range(self.buf.get_iter_at_offset(row["cursor"]), self.buf.get_iter_at_offset(row["anchor"]))
        dialog, col = self.modal(tr("Edit draft", "编辑草稿"), shared_draft=True)
        editor = gtk.TextView(buffer=self.buf, wrap_mode=gtk.WrapMode.WORD_CHAR)
        editor.connect("preedit-changed", self.preedit)
        self.draft_editor = dialog, current

        def release(*_):
            if not self.draft_editor or self.draft_editor[0] is not dialog:
                return
            self.draft_editor = None
            editor.set_editable(False)
            if self.composing and not self.closed and original == owner():
                self.preedit(editor, "")
            if (current() and self.win.get_focus() == focus and self.input.get_mapped()
                    and self.inspector.allowed()):
                self.input.grab_focus()

        dialog.connect("unrealize", release)
        col.append(scroll(editor))
        done = button(tr("Done", "完成"), dialog.close, style="primary")
        done.set_halign(gtk.Align.END)
        col.append(done)
        editor.grab_focus()

    def render(self):
        if self.attachment_picker:
            dialog, active = self.attachment_picker
            if not active():
                dialog.close()
        t = self.snapshot
        self.empty.set_visible(not self.task)
        if self.reader.origin and not self.reader.current():
            self.reader.close()
        self.earlier.sync()
        self.locate_center_hit()
        self.sync_failed()
        self.sync_answer()
        past = t.get("history", []) if t else []
        owner = task_inspector.owner(self)
        original_key = (owner, t.get("attachments") if t else None, history_attachment.allowed(self, self.project))
        if original_key != self.last_originals:
            self.last_originals = original_key
            clear(self.originals)
            if owner:
                history_attachment.add(self, sys.modules[__name__], self.originals, self.task, owner[2], original_key[1])
            self.originals.set_visible(bool(self.originals.get_first_child()))
        past_key = (past, bool(t and t.get("follow")), owner, original_key[2])
        if self.last_past != past_key:
            previous_owner = self.last_past and self.last_past[2]
            self.last_past = past_key
            clear(self.past)
            for turn in past:
                history_panel.add_turn(
                    self, sys.modules[__name__], self.past, turn,
                    lambda cid: self.select(self.project, cid, history=True),
                )
            self.past.set_visible(bool(past))
            # Queue edits and other UI operations can change the generation
            # without opening a new turn. Never scroll back down in that case.
            if owner and (not previous_owner or owner[:4] != previous_owner[:4]):
                self.restore_scroll()
        scope = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.center_scope), None)
        self.find_tasks.set_visible(bool(self.page=="task" and t and not self.compact_detail))
        self.all_tasks.set_visible(bool(self.center and self.center_scope))
        accepted = False
        if self.state is None and self.accepted_refresh:
            accepted = self.accepted_here()
            if not accepted:
                self.accepted_refresh = None
        self.title.set_text(
            (self.center_name + (" · " + self.project_name(scope) if scope else ""))
            if self.center
            else " ".join(t["title"].split())
            if t
            else tr("Message accepted", "消息已受理")
            if accepted
            else tr("New task", "新建任务")
        )
        self.prompt_row.set_visible(bool(t and t["prompt"]))
        self.answer_row.set_visible(bool(t and t["answer"]))
        self.prompt.set_text(t["prompt"] if t else "")
        # Keep socket-clipped answers as small as the existing history previews.
        # The full received text stays in the task, outside the label layout.
        answer = t["answer"] if t else ""
        self.answer.set_text(answer[:4096] if t and t.get("notice") else answer)
        plan = t.get("plan") if t and t.get("taskMode") == "plan" else ""
        self.plan.set_text(plan or "")
        self.plan_actions.render(t)
        inline_plan = bool(plan and not self.plan_actions.key)
        self.plan_title.set_visible(inline_plan)
        self.plan.set_visible(inline_plan)
        self.goals.render(t)
        self.phase.set_text("")
        self.banner.set_text(
            self.state.get("notice", "")
            if self.state
            else tr("Message accepted. Progress is temporarily unavailable.", "消息已受理，暂时无法刷新进度。")
            if accepted
            else tr("Service offline. Start Device Link on this computer.", "服务未连接，请在本机启动设备服务。")
        )
        setup = bool(self.state and self.state.get("setup"))
        self.setup.set_visible(setup)
        if setup:
            self.banner.set_text("")
        elif t and t.get("modelChanged"):
            self.banner.set_text(tr("Model changed. Start a new task.", "模型已更改，请新建任务。"))
        if t and t.get("failedPrompt") == "attachments" and not setup:
            self.banner.set_text(tr("Attachments can’t be restored. Start a new task.",
                                    "无法恢复原附件，请新建任务。"))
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
            phase = names[status] if zh else status.capitalize()
            self.phase.set_text(tr(*reading_panel.LIMITED_REPLY) if reading_panel.reply_limited(t) else phase)
            if t.get("goal"):
                self.phase.set_text(tr("Read-only check", "只读核查") if t["goal"].get("review") else "")
            if status == "waiting":
                review = button(
                    tr("Answer", "回答问题")
                    if t.get("pending") == "question"
                    else tr("Review change", "审批变更"),
                    None, "dialog-question", "primary",
                )
                review.connect("clicked", lambda b: b.get_mapped() and b.get_parent() == self.actions and self.review())
                self.actions.append(review)
        self.phase.set_visible(bool(self.phase.get_text()))
        self.actions.set_visible(bool(t and t["status"] == "waiting"))
        project = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.project), None)
        caption = self.model_name or tr("Set up model", "配置模型")
        self.model_label.set_text(caption)
        self.model_button.update_property([gtk.AccessibleProperty.LABEL], [tr("Model", "模型") + " · " + caption])
        self.model_button.set_sensitive(bool(self.state and not self.busy))
        self.model_button.set_tooltip_text(self.model_name or tr("Set up model", "配置模型"))
        browse = self.task and project and self.project in self.task_files.permitted()
        self.assign.set_sensitive(bool(self.state and not self.busy and (not self.task or browse)))
        empty_scope = tr("No project", "无项目") if self.ordinary() else tr("Choose a project", "选择项目")
        self.scope.set_text(self.project_name(project) if project else empty_scope)
        self.assign.update_property([gtk.AccessibleProperty.LABEL], [self.scope.get_text()])
        self.assign.set_tooltip_text(project["folder"] if project else empty_scope)
        mode = self.current_task_mode()
        available = self.task_modes()
        goal = (t or {}).get("goal")
        goal_mode = bool(goal or (self.goals.creating and not self.task))
        name = tr("Goal", "目标") if goal_mode else self.mode_names.get(mode,tr("Unavailable","不可用"))
        self.mode_label.get_child().get_first_child().set_from_icon_name(
            "starred-symbolic" if goal_mode else {"agent":"system-run-symbolic","chat":"mail-message-new-symbolic","plan":"view-list-symbolic"}.get(mode,"dialog-warning-symbolic")
        )
        self.mode_label.get_child().get_last_child().set_text(name)
        self.mode_label.set_tooltip_text(tr("Mode","模式")+" · "+name)
        self.mode_label.update_property([gtk.AccessibleProperty.LABEL],[self.mode_label.get_tooltip_text()])
        self.assign.set_visible(mode != "chat" and (not self.task or bool(project)))
        self.mode_label.set_visible(bool(self.state))
        self.mode_label.set_sensitive(bool(not self.busy and not self.task and self.edit and (len(available)>1 or mode not in available)))
        if self.state and (mode not in available or (goal_mode and not self.goals.available())):
            self.banner.set_text(tr("This service doesn't support the selected mode.","此服务不支持所选模式。"))
        tier = self.effort()
        self.effort_button.set_visible(bool(tier))
        if tier:
            name = self.effort_title(tier[0])
            self.effort_button.get_child().get_last_child().set_text(name)
            title = tr("Reasoning effort", "思考强度") + " · " + name
            self.effort_button.set_tooltip_text(title)
            self.effort_button.update_property([gtk.AccessibleProperty.LABEL], [title])
            self.effort_button.set_sensitive(not self.busy and (not self.task or bool(t and t.get("follow"))))
        trusted = not goal_mode and (t.get("fullAccess") if t else access_panel.ticket(self))
        permission_title = tr("Full Access", "完全访问") if trusted else tr("Permissions", "权限")
        self.policy.get_child().get_last_child().set_text(permission_title)
        self.policy.set_tooltip_text(permission_title)
        self.policy.update_property([gtk.AccessibleProperty.LABEL], [permission_title])
        self.policy.set_visible(bool(self.state and mode != "chat"))
        self.policy.set_sensitive(not self.busy)
        live = bool(t and t["canStop"] and not goal)
        recovering = bool(t and t.get("recoveringAnswer"))
        self.controls(project, live and not recovering)
        self.halt.set_visible(live)
        self.halt.set_sensitive(live and not self.busy)
        editable = not self.task or live or bool(t and t.get("follow")) or bool(goal)
        self.composer.set_visible(bool(self.state or not self.edit) and (editable or bool(self.contents() or self.files)))
        self.chips.set_sensitive(not (t and t.get("nextTask")))
        self.input.set_editable(bool(self.state and self.edit and editable and not (goal_mode and self.busy)))
        if self.draft_editor:
            dialog, current = self.draft_editor
            if not current():
                dialog.close()
        self.enlarge.set_visible(editable)
        self.enlarge.set_sensitive(bool(self.edit and not self.busy))
        guiding = self.mode == "guide"
        live_title = tr("Guide this run", "追加指引") if guiding else tr("Queue next turn", "排队发送下一轮")
        self.hint.set_text(
            tr("Describe your goal", "描述你的目标") if self.goals.creating
            else tr("Draft", "草稿") if goal
            else live_title
            if live and not recovering
            else tr("Draft from this turn", "本轮草稿")
            if t and t.get("nextTask") and self.files
            else tr("Continue the conversation", "继续对话")
            if t
            else tr("Describe a task for Floe", "描述你想让 Floe 完成的任务")
        )
        self.send.set_visible(not goal and not recovering)
        caption = tr("Set goal", "设置目标") if self.goals.creating else live_title if live else tr("Send", "发送")
        self.send.get_child().get_first_child().set_from_icon_name(
            ("go-next-symbolic" if guiding else "list-add-symbolic") if live else "go-up-symbolic"
        )
        self.send.set_tooltip_text(caption + " · Ctrl+Enter")
        self.send.update_property([gtk.AccessibleProperty.LABEL], [caption])
        if self.state and not self.edit and not self.center:
            self.banner.set_text(
                tr("Access lost. Start a new task or switch conversations.", "访问已失效，请新建任务或切换会话。")
                if (self.project or self.task) and not self.scope_available(self.state, self.project)
                else tr("Draft unavailable", "无法打开草稿")
            )
        self.header()
        self.enable()
        self.restore_draft_focus()

    def switch_mode(self):
        if self.busy or not self.task or not self.edit:
            return
        self.mode = "guide" if self.mode == "enqueue" else "enqueue"
        self.overrides[self.task] = self.mode
        self.changed()
        self.render()

    def attachments(self, project):
        from library_panel import parent_shortcut

        owner = self.project
        dialog, col = self.modal(tr("Attach text", "添加文本附件"), height=525)
        col.append(label(project["folder"], "small", True))
        col.append(
            label(
                tr(
                    "The selected file goes to the model when you send. Do not include secrets.",
                    "发送时，所选文件会交给模型。请勿包含密钥。",
                ),
                wrap=True,
            )
        )
        path = gtk.Entry(placeholder_text=tr("Relative path, e.g. docs/plan.md", "项目内路径，例如 docs/plan.md"))
        entries = box(True)
        listing = scroll(entries)
        listing.set_min_content_height(150)
        col.append(listing)
        col.append(path)
        feedback = label("", "small", True)
        col.append(feedback)

        tools = box()
        col.insert_child_after(tools, listing)
        generation = self.generation
        serial = None

        target = self.task
        run = (self.snapshot or {}).get("run")

        def current():
            return (self.page == "task" and generation == self.generation and self.task == target
                    and (not target or (self.snapshot or {}).get("run") == run)
                    and attachment_selection.allowed(self, owner))

        def active():
            return dialog.get_visible() and current()

        def done():
            foreground = dialog.is_active()
            dialog.close()
            self.render()
            if (foreground and current() and not self.reader.origin and self.inspector.allowed()
                    and self.input.get_mapped() and self.input.get_editable()):
                self.input.grab_focus()

        def release(*_):
            if self.attachment_picker and self.attachment_picker[0] is dialog:
                self.attachment_picker = None

        self.attachment_picker = dialog, active
        dialog.connect("unrealize", release)

        def mode(selecting):
            path.set_visible(not selecting)
            confirm.set_visible(not selecting)

        batch = up = None

        def file_key(_controller, key, _code, mods):
            mods &= gtk.accelerator_get_default_mod_mask()
            if up and parent_shortcut(gdk, key, mods):
                focus = dialog.get_focus()
                return bool(focus and focus.is_ancestor(entries) and up())
            return batch is not None and batch.key(key, mods, window=dialog)

        # Cancel the current selection before the dialog's own Escape handler.
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", file_key)
        dialog.add_controller(keys)

        def browse(folder, returning=None):
            nonlocal serial, batch, up
            batch = up = None
            token = serial = object()
            mode(False)
            clear(entries)
            clear(tools)
            path.set_text("")
            feedback.set_text("")
            origin = dialog.get_focus()

            def live():
                return token is serial and active()

            def change(destination, previous=None):
                if not live() or self.busy or self.composing:
                    return False
                browse(destination, previous)
                return True

            def show(response):
                nonlocal batch, up
                if not live():
                    return
                target = None
                if folder:
                    up = lambda: change(folder.rpartition("/")[0], folder)
                    target = button(folder, up, "go-up")
                    entries.append(target)
                if not response:
                    feedback.set_text(tr("Folder unavailable", "无法打开文件夹"))
                elif response["selection"][3]:
                    batch = attachment_selection.Selection(
                        self, sys.modules[__name__], response["selection"], feedback, live, done, mode
                    )
                    tools.append(batch.bar)
                for entry in response["entries"] if response else ():
                    name = entry["name"]
                    full = (folder + "/" if folder else "") + name
                    if entry["folder"]:
                        item = button(name, lambda f=full: change(f), "folder")
                        if full == returning:
                            target = item
                    else:
                        preview = lambda f=full: live() and path.set_text(f)
                        item = batch.row(full, name, preview) if batch else button(name, preview, "text-x-generic")
                    entries.append(item)
                if target and dialog.is_active() and dialog.get_focus() == origin and not path.get_text():
                    target.grab_focus()

            def load():
                reply = self.call(action="compose", mode="browse", projectID=owner, folder=folder)
                return attachment_selection.listing(self.root, owner, folder, reply)

            self.async_call(load, show)

        def add():
            if not confirm.get_visible() or not confirm.get_sensitive():
                return
            token = serial
            if not active() or self.busy or self.composing:
                return
            file = path.get_text()
            operation = self.edit["operationID"]
            original = self.files.copy()
            confirm.set_sensitive(False)

            def finish(meta):
                if not active():
                    return
                if token is not serial or not confirm.get_visible() or path.get_text() != file:
                    confirm.set_sensitive(True)
                    return
                if self.busy or self.composing or self.edit["operationID"] != operation or self.files != original:
                    feedback.set_text(tr("Draft changed. Select again.", "草稿已变化，请重新选择。"))
                    confirm.set_sensitive(True)
                    return
                notice = meta and attachment_selection.duplicate_notice(self.files, [meta], tr)
                if notice:
                    feedback.set_text(notice)
                    confirm.set_sensitive(True)
                    return
                if not meta or meta["path"] != file or sum(f["size"] for f in self.files) + meta["size"] > 65536:
                    feedback.set_text(
                        tr(
                            "Choose a different project text file (32 KiB each, 64 KiB total).",
                            "请检查文件与权限，文本每份不超过 32 KiB，合计不超过 64 KiB。",
                        )
                    )
                    confirm.set_sensitive(True)
                    return
                try:
                    row = attachment_selection.commit(self.root, owner, self.draft_values(), None, [meta])
                except attachment_selection.ERRORS:
                    feedback.set_text(tr("Check the draft, file version and access.", "请核对草稿、文件版本和权限。"))
                    confirm.set_sensitive(True)
                    return
                self.cancel_save()
                self.files = row["files"].copy()
                self.edit, self.persisted_operation = row, row["operationID"]
                done()
                self.buf.select_range(self.buf.get_iter_at_offset(row["cursor"]), self.buf.get_iter_at_offset(row["anchor"]))

            self.async_call(lambda: self.call(action="compose", mode="attach", projectID=owner, path=file), finish)

        confirm = button(tr("Add", "添加"), add, style="primary")
        confirm.set_halign(gtk.Align.END)
        col.append(confirm)
        browse("")

    def restore_draft(self, owner):
        if (self.recovery.menu or self.recovery.blocked() or not self.recovery.home()
                or not self.input.get_mapped()
                or owner != (self.generation, self.project, self.edit.get("legacy"))):
            return
        self.running.cancel()
        if self.contents() or self.files:
            self.banner.set_text(
                tr("Clear the current draft before restoring.", "请先处理当前文字和附件，再恢复旧草稿。")
            )
            return
        if not self.flush(timeout=0.025):
            return
        try:
            # A flush can see a different legacy revision. Use the one the button offered.
            row = draft(Store(self.root), self.project, None, restore=dict(self.edit, legacy=owner[2]), timeout=0.025)
        except (OSError, ValueError, Reject, sqlite3.Error):
            self.banner.set_text(
                tr("Project or draft changed. Reopen the project.", "项目或草稿已变化，请重新打开项目。")
            )
            return
        self.cancel_save()
        self.load_draft(prepared_home=row)
        self.render()
        self.input.grab_focus()

    def controls(self, project, live):
        self.strategy.set_visible(live)
        self.strategy.set_sensitive(not self.busy)
        self.strategy.set_label(tr("Queue", "排队") if self.mode == "enqueue" else tr("Guide", "引导"))
        self.attach.set_visible(not self.task or attachment_selection.allowed(self, self.project))
        self.attach.set_sensitive(
            bool(self.edit and not self.busy and len(self.files) < 4 and (not project or project["files"]))
        )
        draft_attachment.menu(self.task_files)
        clear(self.chips)
        if project and not self.task and self.edit and self.edit.get("legacy"):
            legacy = self.generation, self.project, self.edit["legacy"]
            restore = button(
                tr("Restore previous project draft", "恢复旧项目草稿"),
                lambda: self.restore_draft(legacy),
                "edit-undo",
            )
            restore.set_sensitive(not self.busy)
            self.chips.append(restore)
        for index, file in enumerate(self.files):
            draft_attachment.chip(self, sys.modules[__name__], index, file)
        t = self.snapshot or {}
        queue, guides = t.get("backlog", []), t.get("guidance", [])
        owner = task_inspector.owner(self)
        revision = t.get("revision")
        native = live and t.get("pendingActions") is True
        interrupted = (t.get("status") == "interrupted" and not t.get("nextTask")
                       and not t.get("modelChanged") and not t.get("goal") and not t.get("sourcePlan"))
        # Streaming output must not dismiss the open menu or move keyboard focus.
        key = (owner, self.busy, live, native, interrupted, revision, queue, guides, t.get("queueFront"),
               t.get("previousTask"), t.get("nextTask"))
        if key == getattr(self, "upcoming_key", None):
            return
        self.upcoming_key = key
        clear(self.upcoming)
        for items, source, title in (
            (queue, "backlog", tr("Queued", "待发送")),
            (guides, "queue", tr("Pending guidance", "待传递指引")),
        ):
            if items:
                heading = title if live else tr("Not sent", "未发送")
                self.upcoming.append(label(f"{heading} · {len(items)}", "section"))
            for i, item in enumerate(items):
                row = box(spacing=4)
                preview = label(item["text"].strip(), wrap=True, hexpand=True)
                preview.set_lines(2)
                preview.set_ellipsize(pango.EllipsizeMode.END)
                row.append(preview)
                if owner and (live or source == "backlog" or interrupted):
                    self.pending_menu(row, owner, revision, source, item, i, len(items), live, native, interrupted)
                self.upcoming.append(row)
        if t.get("previousTask") or t.get("nextTask"):
            turns = box(spacing=4, halign=gtk.Align.CENTER)
            for key, title, icon in (
                ("previousTask", tr("Previous turn", "上一轮"), "go-previous"),
                ("nextTask", tr("Next turn", "下一轮"), "go-next"),
            ):
                if t.get(key):
                    turns.append(button(title, lambda cid=t[key]: self.select(t["projectID"], cid, history=True),
                                        icon, only=True))
            self.upcoming.append(turns)

    def pending_menu(self, row, owner, revision, source, item, index, count, live, native, interrupted):
        actions = box(True, 2)
        pop = gtk.Popover(child=actions)
        title = tr("Message actions", "消息操作")
        more = gtk.MenuButton(icon_name="view-more-symbolic", tooltip_text=title, sensitive=not self.busy)
        more.update_property([gtk.AccessibleProperty.LABEL], [title])
        more.set_popover(pop)
        row.append(more)
        guide = source == "queue"

        def add(name, mode, icon):
            def choose():
                pop.popdown()
                if row.get_parent() == self.upcoming and row.get_mapped():
                    self.pending_command(owner, revision, source, item, mode, native)

            control = button(name, choose, icon)
            if mode == "recall":
                def availability(*_):
                    control.set_sensitive(bool(self.edit and not self.files and not self.contents()
                                               and self.input.get_editable() and not self.composing))
                pop.connect("show", availability)
            actions.append(control)

        if interrupted:
            add(tr("Copy full text", "复制全文"), "copy", "edit-copy")
        if live:
            if native or not guide:
                add(tr("Edit", "编辑"), "edit", "document-edit")
            if native:
                add(tr("Return to input", "撤回到输入框"), "recall", "edit-undo")
            if guide:
                add(tr("Return to queue", "移回队列"), "demote", "list-add")
            else:
                if index:
                    add(tr("Move up", "上移"), "up", "go-up")
                if index + 1 < count:
                    add(tr("Move down", "下移"), "down", "go-down")
                if index and self.snapshot.get("queueFront"):
                    add(tr("Move to front", "移到队首"), "front", "go-top")
                add(tr("Guide now", "转为当前运行指引"), "promote", "go-next")
        if not guide or native:
            add(tr("Remove", "移除"), "remove", "window-close")

    def pending_command(self, owner, revision, source, item, mode, native):
        from desktop_ops import pending_action

        def current():
            if self.busy or task_inspector.owner(self) != owner:
                return False
            t = self.snapshot
            entries = t["guidance" if source == "queue" else "backlog"]
            return (t["revision"] == revision and item in entries
                    and (not native or t.get("pendingActions") is True))

        if not current() or vars(self).get("_plan_edit"):
            return
        if mode == "copy":
            if self.snapshot.get("status") != "interrupted":
                return
            try:
                value = pending_action(Store(self.root), owner[:4], revision, source, item["id"], "copy")
            except (Reject, OSError, ValueError, KeyError, TypeError, sqlite3.Error):
                value = ""
            if current():
                preview = value[:256] if source == "queue" else value
                if preview == item["text"] and local_reading.visible(value):
                    self.win.get_clipboard().set(value)
                else:
                    self.banner.set_text(tr("Message changed or unavailable.", "消息已变更或无法读取。"))
                    self.refresh()
            return
        data = dict(mode=mode, task=owner[1], run=owner[2], projectID=owner[0],
                    revision=revision, item=item["id"], operationID=uid())
        if mode != "edit" and not (native and (mode == "recall" or (source == "queue" and mode == "remove"))):
            self.mutate(lambda: self.call(action="compose", **data))
            return
        conflict = tr("Message or draft changed. Check the queue.", "消息或草稿已变化，请核对队列。")
        errors = (Reject, OSError, ValueError, KeyError, TypeError, sqlite3.Error)
        try:
            args = (Store(self.root), owner[:4], revision, source, item["id"])
            if mode == "edit":
                content = pending_action(*args, "read") if native else item["text"]
            elif mode == "recall":
                if (not self.edit or self.composing or self.files or self.contents()
                        or not self.input.get_editable() or not self.flush(timeout=0.05)):
                    return
                draft = pending_action(*args, "recall", draft_revision=self.edit["revision"])
                self.cancel_save()
                self.saved_selection = None
                self.load_draft(prepared_home=draft)
                self.enable()
                self.input.grab_focus()
            else:
                pending_action(*args, "remove")
        except errors:
            self.banner.set_text(conflict)
            self.refresh()
            return
        if mode != "edit":
            self.refresh()
            return

        title = (tr("Edit guidance", "编辑指引") if source == "queue"
                 else tr("Edit queued message", "编辑待发消息"))
        plan = not native and source == "backlog" and self.snapshot.get("sourcePlan")
        if plan and (not self.edit or not self.draft_source):
            self.banner.set_text(conflict)
            return
        sealed = settled = False
        # This editor has a separate IM context from the main draft.
        composing = False
        dialog, col = self.modal(title, height=320, can_escape=lambda: not composing)
        editor = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR)
        buf = editor.get_buffer()
        buf.set_text(content)
        col.append(scroll(editor))
        footer = box()
        error = label("", "small", wrap=True, hexpand=True)
        footer.append(error)

        operation = self.edit and self.edit["operationID"]
        draft_source = self.draft_source if operation else None
        restore = None

        def original_store():
            store = Store(self.root)
            if self.draft_source != draft_source or self.draft_owner(store) != draft_source:
                raise Reject("conflict")
            return store

        def preedit(_editor, text):
            nonlocal composing
            composing = bool(text)
            commit.set_sensitive(not composing and (not plan or (editor.get_visible() and not sealed)))
            if restore:
                restore.set_sensitive(not composing)

        def take_back():
            if composing or not dialog.get_visible():
                return
            if (self.busy or self.composing or self.draft_editor or task_inspector.owner(self) != owner
                    or not self.edit or self.edit["operationID"] != operation or not self.input.get_editable()):
                error.set_text(conflict)
                return
            value = buf.get_text(*buf.get_bounds(), False)
            if not value.strip():
                error.set_text(tr("Enter a message.", "请输入消息。"))
                return
            try:
                row = local_reading.restore_pending_edit(
                    original_store(), owner[:4], item["id"], self.draft_values(), value
                )
            except errors as exc:
                error.set_text(tr("Draft too long", "草稿过长") if str(exc) == "tooLarge" else conflict)
                return
            self.cancel_save()
            self.saved_selection = None
            dialog.close()
            self.load_draft(prepared_home=row)
            self.enable()
            self.input.grab_focus()

        def failed():
            nonlocal restore
            error.set_text(conflict)
            if native and not restore and operation and task_inspector.owner(self) == owner:
                try:
                    store = original_store()
                    with store.tx(timeout=0.05) as db:
                        local_reading.check_pending_edit(store, db, owner[:4], item["id"])
                except errors:
                    return
                error.set_text(tr("No longer pending. You can keep your edit as a draft.",
                                  "此消息已不在队列中，可将修改放回草稿。"))
                restore = button(tr("Restore to composer", "放回原输入框"), take_back)
                footer.append(restore)

        def save():
            if composing or not dialog.get_visible():
                return
            if plan and (sealed or not editor.get_visible() or not attached()):
                return
            value = buf.get_text(*buf.get_bounds(), False)
            if not current() and not plan:
                failed()
                return
            if not value.strip() or len(value.encode()) > 16384:
                error.set_text(tr("Enter a message up to 16 KiB.", "请输入不超过 16 KiB 的消息。"))
                return
            if native:
                try:
                    pending_action(*args, "edit", value=value)
                except errors:
                    failed()
                    self.refresh()
                    return
                dialog.close()
                self.refresh()
            elif plan:
                save_plan(value)
            else:
                data["text"] = value
                dialog.close()
                self.mutate(lambda: self.call(action="compose", **data))

        footer.append(button(tr("Close", "关闭") if plan else tr("Cancel", "取消"), dialog.close))
        commit = button(tr("Save", "保存"), save, style="primary")
        editor.connect("preedit-changed", preedit)
        footer.append(commit)
        col.append(footer)
        if not plan:
            editor.grab_focus()
            return

        # A plan execution can edit backlog text through compose, but it has
        # no pendingActions. Never recreate a row or merge into a later draft.
        from threading import Event
        import schedule_panel

        ended = Event()
        root = self.root
        hidden = tr("Checking task access…", "正在核对任务权限…")
        uncertain = tr("Save not confirmed. Copy your edit before closing and check the queue.",
                       "未确认保存。请先复制修改的文字，关闭后核对队列。")

        def attached():
            return (not ended.is_set() and vars(self).get("_plan_edit") is watch
                    and dialog.get_visible() and not self.closed and self.page == "task"
                    and (self.project, self.task, self.generation) == (*owner[:2], owner[4]))

        def detach(*_):
            ended.set()
            buf.set_text("")
            if vars(self).get("_plan_edit") is watch:
                self._plan_edit = None

        def verify(store, db):
            row = task_inspector.current(store, db, owner)
            if row.get("sourcePlan") != plan:
                raise Reject("conflict")

        def bound(store):
            return (attached() and task_inspector.owner(self) == owner
                    and self.snapshot.get("sourcePlan") == plan and draft_source is not None
                    and self.draft_source == draft_source == self.draft_owner(store))

        def conceal():
            editor.set_visible(False)
            commit.set_sensitive(False)
            error.set_text(hidden)

        def reveal():
            def show():
                if attached() and dialog._review_can_present() and (not sealed or settled):
                    error.set_text(uncertain if sealed else "")
                    editor.set_visible(True)
                    commit.set_sensitive(not sealed and not composing)
                    editor.grab_focus()
            dialog._check_copy_activation(show)

        def watch(reply, state):
            if not attached() or (state is not None and not self.scope_available(state, owner[0])):
                dialog.destroy()
                return
            try:
                if not reply or self.draft_owner(Store(root)) != draft_source:
                    conceal()
                    return
            except errors:
                conceal()
                return
            row = reply[1]
            if (not row or row.get("archived") or row.get("sourcePlan") != plan
                    or (row["projectID"], row["id"], row["run"], row["thread"]) != owner[:4]):
                dialog.destroy()
            elif not editor.get_visible() and (not sealed or settled):
                reveal()

        def save_plan(value):
            nonlocal sealed
            sealed = True
            editor.set_editable(False)
            conceal()

            def finish(reply):
                nonlocal settled
                if settled or not attached():
                    return
                settled = True
                if (isinstance(reply, dict) and reply.get("sourcePlan") == plan
                        and tuple(reply.get(k) for k in ("projectID", "id", "run", "thread")) == owner[:4]
                        and reply.get("revision") == revision + 1
                        and isinstance(reply.get("backlog"), list)
                        and dict(id=item["id"], text=value) in reply["backlog"]):
                    dialog.close()
                else:
                    reveal()
                self.refresh(invalidate=True)

            def write():
                if ended.is_set():
                    return
                store = Store(root)
                if self.draft_owner(store) != draft_source:
                    return
                with store.tx(timeout=0.025) as db:
                    db.execute("PRAGMA query_only=ON")
                    db.rollback()
                    verify(store, db)
                if not ended.is_set():
                    return self.call(action="compose", **data, text=value)

            if current():
                error.set_text(tr("Saving…", "正在保存…"))
                self.async_call(write, finish)
            else:
                finish(None)

        self._plan_edit = watch
        if self.loading:
            self.refresh(invalidate=True)
        dialog.connect("unrealize", detach)
        schedule_panel._activation(self, sys.modules[__name__], dialog, lambda: (verify, bound))
        conceal()
        reveal()

    def submit(self):
        self.enable()
        if self.busy or not self.send.get_sensitive() or not self.flush():
            return
        if self.goals.creating:
            self.goals.open("start")
            return
        data = dict(operationID=self.edit["operationID"], text=self.contents(), projectID=self.project)
        tier = self.effort()
        if tier and (not self.task or self.snapshot.get("follow") or self.mode != "guide"):
            data.update(reasoningEffort=tier[0], modelBinding=self.state["modelBinding"])
        if self.task:
            data["task"] = self.task
            if self.files:
                if not attachment_selection.allowed(self, self.project):
                    return
                data.update(files=self.files.copy(), draftRevision=self.edit["revision"])
            if self.snapshot.get("follow"):
                data["run"] = self.snapshot["run"]
                self.mutate(lambda: self.call(action="compose", mode="follow", **data), data)
            elif self.mode == "guide":

                def guide():
                    self.call(action="guide", **data)
                    return self.call(action="compose", mode="read", task=data["task"])

                self.mutate(guide, data)
            else:
                data["run"] = self.snapshot["run"]
                self.mutate(lambda: self.call(action="compose", mode="enqueue", **data), data)
        else:
            if self.task_mode not in self.task_modes() or self.edit.get("taskMode","agent") != self.task_mode:
                return
            if "taskModes" in self.state:
                data["taskMode"] = self.task_mode
            data["modelBinding"] = self.state["modelBinding"]
            data["draftRevision"] = self.edit["revision"]
            if self.ordinary():
                data["ordinary"] = True
                if self.state.get("privateFiles") and self.task_mode == "agent":
                    data["privateFiles"] = True
            data["files"] = self.files.copy()
            consent = access_panel.ticket(self)
            if consent:
                data["desktopConsent"] = consent
            self.mutate(lambda: self.call(action="compose", mode="start", **data), data)

    def stop_request(self, task):
        data = dict(operationID=uid())
        if task.get("recoveringAnswer"):
            data["run"] = task["run"]
        return self.api("/api/tasks/" + task["id"] + "/stop", data)

    def stop(self):
        if (self.snapshot or {}).get("goal"):
            self.goals.open("stop", self.goals.bound)
            return
        if self.task and self.snapshot and self.snapshot["canStop"] and not self.busy:
            task = self.snapshot
            if task["id"] != self.task:
                return

            def cancel():
                # The stop reply has the compact API shape. Only a fresh native
                # snapshot has the thread, mode and original review identifiers.
                self.stop_request(task)
                return self.call(action="compose", mode="read", task=task["id"])

            self.mutate(cancel)

    def mutate(self, work, sent=None):
        self.accepted_refresh = None
        source = self.draft_source if sent and (not self.task or (self.snapshot or {}).get("follow")) else None
        self.busy = True
        self.generation += 1
        generation = self.generation
        self.render()

        def finish(t):
            self.busy = False
            if sent:
                if (self.generation != generation or self.project != sent["projectID"]
                        or self.task != sent.get("task") or not self.edit):
                    self.refresh()
                    return
                if self.task and t and t["id"] != self.task and (
                        t.get("previousTask") != self.task or sent.get("run") != (self.snapshot or {}).get("run")):
                    t = None
            save_error = None
            if t and t["projectID"] == self.project:
                if sent:
                    if self.edit["operationID"] == sent["operationID"]:
                        self.edit = None
                        self.buf.set_text("")
                    else:
                        # The service consumed the submitted revision. Bind subsequent
                        # edits to the acknowledged follow-up before saving. Keep the
                        # original store identity and never overwrite a newer draft.
                        if self.task and t["id"] != self.task:
                            self.task = t["id"]
                            if self.draft_source:
                                self.draft_source = (self.project, self.task, *self.draft_source[2:])
                            if self.project:
                                self.edit.update(task=self.task, run=t["run"])
                        elif (self.task and t.get("pendingActions") and t.get("run") == sent.get("run")
                              and t["run"] == (self.snapshot or {}).get("run")):
                            # The newly queued ID may already own the next turn.
                            # Resolve the first edit against the acknowledged queue.
                            self.snapshot = t
                        self.files = []
                        self.edit.update(revision=None, content="", anchor=0, cursor=0, files=[])
                        if not self.flush():
                            save_error = self.banner.get_text()
                    if not self.edit or self.task:
                        self.task = t["id"]
                        self.snapshot = t
                        if self.edit is None:
                            self.load_draft()
                        # Only a confirmed start or follow that actually selected the
                        # returned turn. A new home draft stays on its own route.
                        if (source and not save_error and self.task != sent.get("task")
                                and source[:2] == (self.project, t.get("previousTask"))
                                and self.draft_source == (self.project, self.task, *source[2:])):
                            key = self.project, self.task, t["run"], t["thread"], generation
                            self.accepted_refresh = key, self.draft_source, sent["operationID"]
                    else:
                        self.snapshot = None
                else:
                    self.snapshot = t
                    self.flush()
            else:
                self.flush()
            self.render()
            self.sidebar()
            if save_error:
                self.banner.set_text(save_error)
            if not t:
                if sent and sent.get("files") and sent.get("task"):
                    self.banner.set_text(tr("Check recent tasks, attachment versions and access.",
                                            "请核对最近任务、附件版本和权限。"))
                else:
                    self.banner.set_text(tr("Not confirmed. Check recent tasks.", "未收到确认，请查看最近任务。"))
            self.refresh()

        self.async_call(work, finish)

    def modal(self, title, parent=None, height=600, *, panel=None, width=680, shared_draft=False, can_escape=None):
        self.pending_return.request = None
        self.running.cancel()
        self.inspector.dismiss()
        dialog = gtk.Window(
            title=title,
            modal=True,
            transient_for=parent or self.win,
            default_width=width,
            default_height=height,
            destroy_with_parent=True,
        )
        if not shared_draft and parent is None and self.page == "task" and self.edit and self.buf.get_has_selection():
            # A secondary GTK entry can claim X11 PRIMARY and collapse the editor's selection.
            mark = self.saved_selection = (
                self.edit["operationID"],
                self.buf.get_iter_at_mark(self.buf.get_insert()).get_offset(),
                self.buf.get_iter_at_mark(self.buf.get_selection_bound()).get_offset(),
            )

            def restore(*_):
                if self.saved_selection is mark:
                    self.saved_selection = None
                    if not self.closed and self.edit and self.edit["operationID"] == mark[0]:
                        self.buf.select_range(
                            self.buf.get_iter_at_offset(mark[1]), self.buf.get_iter_at_offset(mark[2])
                        )

            dialog.connect("unrealize", restore)
        dialog.add_css_class("floe")
        content = panel if panel is not None else margins(box(True, 14), 22)
        dialog.set_child(content if panel is not None else scroll(content))
        head = box(height_request=52)
        head.append(label(title, "title", hexpand=True, margin_start=22))
        titlebar(dialog, head)
        def escape(_, key, *_args):
            if key != gdk.KEY_Escape:
                return False
            if can_escape is None or can_escape():
                dialog.close()
            return True

        keys = gtk.EventControllerKey()
        keys.connect("key-pressed", escape)
        dialog.add_controller(keys)
        dialog.present()
        return dialog, content

    def providers(self, dialog, col, search):
        status = label(tr("Loading…", "正在读取…"), "small", True)
        col.append(status)

        def show(cfg):
            if not dialog.get_visible():
                return
            if not cfg:
                status.set_text(tr("Start the device service first.", "请先启动设备服务。"))
                return
            form = box(True, 14)
            col.append(form)
            form.add_css_class("card")
            names = ("chat", "responses", "anthropic")
            protocol = gtk.DropDown.new_from_strings(
                ["OpenAI Chat Completions", "OpenAI Responses", "Anthropic Messages"]
            )
            protocol.set_selected(names.index(cfg["provider"]))
            endpoint = gtk.Entry(text=cfg["baseUrl"], placeholder_text="https://…")
            model = gtk.Entry(text=cfg["model"])
            secret = gtk.PasswordEntry()
            secret.set_property("placeholder-text", tr("Enter an API key", "输入 API 密钥"))
            auth = gtk.CheckButton(
                label=tr("Use an API key", "使用 API 密钥"),
                active=cfg["temporary"] or cfg["authenticated"],
            )
            secret.set_visible(auth.get_active())

            def field(title, widget):
                row = box(spacing=10)
                row.append(label(title, width_request=106))
                widget.set_hexpand(True)
                widget.update_property([gtk.AccessibleProperty.LABEL], [title])
                row.append(widget)
                form.append(row)

            if not cfg["model"]:
                status.set_text(tr("Not configured", "未配置"))
            else:
                status.set_text(
                    (tr("Workbench", "工作台") if cfg["custom"] else tr("Device settings", "设备配置"))
                    + " · "
                    + cfg["model"]
                    + (
                        tr(" · System keyring", " · 系统密钥环") if cfg.get("keyring") and cfg["authenticated"] else tr(" · Key in memory", " · 已临时保存密钥")
                        if cfg["authenticated"]
                        else tr(" · Key required", " · 需要密钥")
                        if cfg["temporary"]
                        else tr(" · No key", " · 无密钥")
                    )
                )

            def choose(provider, url, identifier):
                # Never infer a stored account from an endpoint. The original
                # change handlers discard a pending credential on any switch.
                if (provider, url, identifier) != (names[protocol.get_selected()], endpoint.get_text(), model.get_text()):
                    clear_secret()
                    protocol.set_selected(names.index(provider))
                    endpoint.set_text(url)
                    model.set_text(identifier)
                    error.set_text(
                        tr("Re-enter the key for this selection.", "请为新选择重新输入密钥。")
                        if auth.get_active() else ""
                    )
                model.grab_focus()

            def browse():
                import provider_catalog
                if catalog.get_mapped() and not search.details:
                    provider_catalog.browse(self, sys.modules[__name__], dialog, choose)

            catalog = button(tr("Provider catalog", "供应商目录"), browse, "system-search")
            form.append(catalog)
            field(tr("API type", "接口类型"), protocol)
            field(tr("Endpoint", "服务地址"), endpoint)
            field(tr("Model ID", "模型 ID"), model)
            form.append(auth)
            form.append(secret)

            error = label("", wrap=True)

            def clear_secret(*_):
                secret.set_text("")
                secret.set_visible(auth.get_active())
                error.set_text("")

            auth.connect("toggled", clear_secret)
            endpoint.connect("changed", clear_secret)
            chosen = list(cfg.get("selectedModels", []))
            available = chosen.copy()
            remember = gtk.CheckButton(label=tr("Save in system keyring", "存入系统密钥环"),
                                       active=cfg.get("keyring", False))
            remember.set_sensitive(auth.get_active())
            auth.connect("toggled", lambda *_: remember.set_sensitive(auth.get_active()))
            form.append(remember)
            can_reuse = bool(cfg.get("custom") and cfg["authenticated"])
            if can_reuse:
                secret.set_property("placeholder-text", tr("Blank keeps this key", "留空继续使用原密钥"))
            def switched(*_):
                nonlocal can_reuse
                can_reuse = False
                remember.set_active(False)
                chosen.clear()
                available.clear()
                reviewer.set_text("")
                secret.set_property("placeholder-text", tr("Enter an API key", "输入 API 密钥"))
            reviewer = gtk.Entry(text=cfg.get("reviewer", ""), placeholder_text=tr("Optional", "可选"))
            thinking = gtk.CheckButton(label=tr("Reviewer reasoning", "审批模型思考"), active=cfg.get("thinking", False))
            endpoint.connect("changed", switched)
            protocol.connect("notify::selected", switched)
            def draft():
                return dict(action="provider", revision=cfg["revision"], provider=names[protocol.get_selected()],
                            model=model.get_text().strip(), baseUrl=endpoint.get_text().strip(),
                            key=secret.get_text() if auth.get_active() else "",
                            reuse=auth.get_active() and not secret.get_text() and can_reuse)

            def select_models():
                if not available:
                    error.set_text(tr("Fetch models or enter a model ID.", "请获取模型或直接输入模型 ID。"))
                    return
                detail, page = search.push(tr("Select models", "选择模型"))
                find = gtk.SearchEntry(placeholder_text=tr("Search models", "搜索模型"))
                page.append(find)
                page.append(label(tr("Tick models to keep. Click a name to set the default.",
                                     "勾选要保留的模型，点击名称设为默认。"), wrap=True))
                rows = box(True, 4)
                page.append(rows)
                def show_rows(*_):
                    clear(rows)
                    for name in available:
                        if find.get_text().casefold() not in name.casefold():
                            continue
                        line = box(spacing=6)
                        tick = gtk.CheckButton(active=name in chosen)
                        def toggle(widget, name=name):
                            if widget.get_active() and name not in chosen:
                                chosen.append(name)
                            elif not widget.get_active() and name in chosen:
                                chosen.remove(name)
                        def use(name=name):
                            if name not in chosen:
                                chosen.append(name)
                            model.set_text(name)
                            detail.close()
                        tick.connect("toggled", toggle)
                        line.append(tick)
                        line.append(button(name, use))
                        rows.append(line)
                find.connect("search-changed", show_rows)
                show_rows()

            def request(mode):
                nonlocal saving
                if saving:
                    return
                payload = dict(draft(), mode=mode)
                if auth.get_active() and not (payload["key"] or payload["reuse"]):
                    secret.grab_focus()
                    return
                saving = True
                form.set_sensitive(False)
                error.set_text(tr("Connecting…", "正在连接…"))
                def finish(result):
                    nonlocal saving
                    saving = False
                    form.set_sensitive(True)
                    if not result:
                        error.set_text(tr("Request failed. Check the endpoint and key. Your list is unchanged.",
                                          "请求失败，请检查地址和密钥。已保留原列表。"))
                    elif mode == "probe":
                        error.set_text(tr("Model replied. Settings are still unsaved.", "模型已回复，设置尚未保存。"))
                    else:
                        available[:] = dict.fromkeys(chosen + result["models"])
                        error.set_text(tr("Models fetched", "已获取模型") + " · " + str(len(result["models"])))
                        select_models()
                self.async_call(lambda: self.call(**payload), finish)
            row = box(spacing=6)
            row.append(button(tr("Fetch models", "获取模型"), lambda: request("discover")))
            row.append(button(tr("Select", "选择模型"), select_models))
            row.append(button(tr("Test model", "测试模型"), lambda: request("probe")))
            form.append(row)
            field(tr("Reviewer ID", "审批模型 ID"), reviewer)
            form.append(thinking)
            form.append(label(tr("Optional second opinion on document writes. Choose a saved ID. You still confirm changes.",
                                 "可填已选模型 ID 辅助审核文档写入。文件修改仍由你确认。"), "small", True))
            protocol.connect("notify::selected", clear_secret)
            # A catalog is a child of this form. Cancel must preserve unsaved input.
            col.connect("unmap", lambda *_: None if search.details else clear_secret())
            dialog.connect("unrealize", clear_secret)
            col.append(
                label(
                    tr(
                        "Applies to the desktop and paired browsers. Remote execution stays unchanged.",
                        "用于桌面和已配对浏览器，远程执行设置不变。",
                    ),
                    "small",
                    True,
                )
            )
            col.append(error)
            def can_leave():
                if saving:
                    return False
                # Unmapping this form clears temporary authentication. Do not discard a pending edit.
                if secret.get_delegate().get_buffer().get_length():
                    error.set_text(tr("Save or clear the temporary key first.", "请先保存或清空临时密钥。"))
                    return False
                return True

            search.can_leave = can_leave
            search.bind(catalog=catalog, protocol=protocol, endpoint=endpoint, model=model, auth=auth)
            buttons = box(spacing=10)
            col.append(buttons)
            saving = False
            dialog.connect("close-request", lambda *_: saving)

            def save(reset=False):
                nonlocal saving
                if saving:
                    return
                payload = dict(action="provider", mode="reset" if reset else "save", revision=cfg["revision"])
                if not reset:
                    if auth.get_active() and not secret.get_text() and not can_reuse:
                        error.set_text(
                            tr(
                                "Enter the key or turn off API key authentication.",
                                "请输入密钥，或关闭密钥认证。",
                            )
                        )
                        secret.grab_focus()
                        return
                    payload.update(
                        **draft(), selectedModels=list(dict.fromkeys([model.get_text().strip(), *chosen])),
                        keyring=auth.get_active() and remember.get_active(), reviewer=reviewer.get_text().strip(),
                        thinking=thinking.get_active(),
                    )
                clear_secret()
                saving = True
                dialog.get_child().set_sensitive(False)

                def change():
                    try:
                        reply = self.call(**payload)
                        return "cleanup" if reply.get("cleanupPending") else "saved"
                    except Reject as exc:
                        return str(exc)
                    finally:
                        payload.clear()

                def done(result):
                    nonlocal saving
                    saving = False
                    dialog.get_child().set_sensitive(True)
                    if result == "saved":
                        dialog.close()
                        self.refresh()
                        return
                    if result == "cleanup":
                        error.set_text(tr("Saved. Remove the old Floe entry from your keyring.", "已保存。请在密钥环中移除旧 Floe 条目。"))
                    elif result == "keyring":
                        error.set_text(tr("Unlock the keyring or turn off key storage.", "请解锁系统密钥环或关闭保存密钥。"))
                    elif result == "busy":
                        error.set_text(tr("Finish or stop active tasks first.", "请先完成或停止当前任务。"))
                    elif result == "conflict":
                        error.set_text(
                            tr("Settings changed. Reopen this window.", "设置已更改，请重新打开此窗口。")
                        )
                    elif not result or result == "unavailable":
                        error.set_text(tr("Check the service and reopen settings.", "请检查服务并重新打开设置。"))
                    else:
                        error.set_text(
                            tr(
                                "Check the endpoint, model ID and key. Use HTTPS or loopback HTTP.",
                                "请检查地址、模型 ID 和密钥。仅支持 HTTPS 或本机回环 HTTP。",
                            )
                        )

                self.async_call(change, done)

            if cfg["custom"]:
                buttons.append(button(tr("Use device settings", "恢复设备配置"), lambda: save(True)))
            buttons.append(box(hexpand=True))
            buttons.append(button(tr("Cancel", "取消"), dialog.close))
            buttons.append(button(tr("Save", "保存"), save, style="primary"))

        self.async_call(lambda: self.call(action="provider", mode="read"), show)

    def reuse(self, value=None):
        if (self.busy or self.composing or self.draft_editor or not self.task or not self.snapshot
                or not self.edit or not self.input.get_editable()):
            return
        # A personal conversation also has a working caret, even though its
        # stored draft lacks the project attachment fields.
        saved = dict(self.draft_values(), task=self.task)
        suffix = ("\n" if saved["content"] else "") + (self.snapshot["prompt"] if value is None else value)
        try:
            row = local_reading.append_change(saved, saved["content"] + suffix)
        except Reject as exc:
            self.banner.set_text(tr("Draft too long", "草稿过长") if str(exc) == "tooLarge"
                                 else tr("Draft changed. Try again.", "草稿已更改，请重试。"))
            return
        # Keep X11 PRIMARY while extending the same buffer. The usual changed
        # and mark-set handlers persist the text, selection and attachments.
        self.buf.insert(self.buf.get_end_iter(), suffix)
        self.buf.select_range(self.buf.get_iter_at_offset(row["cursor"]), self.buf.get_iter_at_offset(row["anchor"]))
        self.input.grab_focus()

    def settings(self, initial=None):
        # Application shortcuts must not stack another settings window over a modal.
        if self.closed or any(
            d.get_visible() and d.get_modal() and d.get_transient_for() == self.win
            for d in gtk.Window.list_toplevels()
        ):
            return
        self.recovery.cancel()
        categories = [tr("General", "通用"), tr("Model providers", "模型供应商"), tr("Devices", "设备")]
        categories.append(tr("Data & storage", "数据与存储"))
        icons = ["gear", "preferences-other", "computer", "drive-harddisk"]
        skills = (self.state or {}).get("localSkills") is True
        if skills:
            categories.append(tr("Skills", "技能"))
            icons.append("application-x-addon")
        layout = box()
        rail = box(True, 6, width_request=196)
        rail.add_css_class("rail")
        rail.set_margin_top(0)
        layout.append(rail)
        main = box(True, hexpand=True)
        layout.append(main)
        route = settings_search.Route(initial, min(836, self.win.get_width() - 32))
        back = button(tr("Settings", "设置"), lambda: categories_page(), "go-previous")
        back.set_halign(gtk.Align.START)
        main.append(margins(back, 8))
        pages = gtk.Stack(vexpand=True)
        main.append(pages)
        panels = []
        choices = []
        for i, name in enumerate(categories):
            page = margins(box(True, 14), 22)
            heading = label("Skill Hub" if i == 4 else name, "title")
            page.append(heading)
            pages.add_named(scroll(page), str(i))
            panels.append(page)
            choice = button(name, lambda idx=i: navigate(idx), icons[i])
            rail.append(choice)
            choices.append(choice)

        search = None

        def arrange():
            rail.set_hexpand(route.compact)
            # A width change only rearranges the rail, not the open subpage.
            if not (search and search.details):
                pages.set_visible_child_name(str(route.index))
            if route.rail:
                rail.set_visible(True)
            main.set_visible(route.detail)
            rail.set_visible(route.rail)
            back.set_visible(route.compact and not (search and search.details))
            for idx, choice in enumerate(choices):
                if route.detail and route.index == idx:
                    choice.add_css_class("selected")
                else:
                    choice.remove_css_class("selected")

        def navigate(index):
            if not search.leave_details(index):
                return False
            search.unmark()
            route.open(index)
            arrange()
            if route.compact:
                back.grab_focus()
            return True

        def categories_page():
            if search.details:
                return search.pop()
            if route.compact and route.detail:
                if not search.can_leave():
                    return False
                search.unmark()
                route.back()
                arrange()
                choices[route.index].grab_focus()
            return True

        def resize(widget, _clock):
            if route.resize(widget.get_width()):
                arrange()
            return True

        arrange()
        layout.add_tick_callback(resize)
        focus = self.win.get_focus()

        def inspector_search():
            if not self.inspector_open:
                return None
            browser = self.inspector.browser
            return browser.query if browser else self.task_files.filter

        query = inspector_search()
        mark = self.library.bookmark(query) if query and focus and focus.is_ancestor(query) else None
        dialog, _ = self.modal(
            tr("Settings", "设置"),
            panel=layout,
            width=min(836, self.win.get_width() - 32),
            height=min(560, self.win.get_height() - 30),
        )
        col, model_page, device_page, storage_page = panels[:4]
        self.holidays.settings_header(dialog)
        search = settings_search.Search(
            sys.modules[__name__], dialog, rail, panels, route, navigate, categories_page
        )
        search.attach(pages, back)
        if skills:
            import skill_panel
            skill_panel.Skills(self, sys.modules[__name__], search, panels[4])
            search.bind(skills=panels[4])
        before = self.page, self.task, self.project, self.generation
        def return_focus(*_):
            if (self.closed or self.page != "task" or self.busy or self.composing
                    or before != (self.page, self.task, self.project, self.generation)
                    or self.win.get_focus() != focus):
                return
            # Settings search can take X11 PRIMARY from a selection in Find.
            if mark and inspector_search() is query and query.get_mapped():
                self.library.focus_filter(query, mark)
            elif not isinstance(focus, gtk.Editable) and self.edit and self.input.get_mapped():
                self.input.grab_focus()

        dialog.connect("unrealize", return_focus)
        self.providers(dialog, model_page, search)
        import linux_updates
        version = ".".join(map(str, linux_updates.CURRENT))
        update_status = label("Floe Linux " + version, "small", True)
        update_link = box()
        def lookup():
            check_updates.set_sensitive(False)
            clear(update_link)
            def done(value):
                check_updates.set_sensitive(True)
                if not value:
                    update_status.set_text(tr("Could not check for updates.", "未能检查更新。"))
                elif not value["newer"]:
                    update_status.set_text(tr("Up to date", "已是最新版本") + " · " + version)
                else:
                    update_status.set_text(tr("Update available", "有新版本") + " · " + value["tag"])
                    update_link.append(gtk.LinkButton.new_with_label(value["url"], tr("Download", "下载")))
            self.async_call(linux_updates.latest, done)
        check_updates = button(tr("Check for updates", "检查更新"), lookup, "view-refresh")
        for child in (update_status, check_updates, update_link):
            storage_page.append(child)
        search.bind(updates=check_updates)
        import public_web
        consent = gtk.CheckButton(label=tr("Public web for tasks and Temporary Chat", "允许桌面任务和临时聊天访问公开网页"))
        address = gtk.Entry(placeholder_text=tr("Optional HTTPS SearXNG search URL", "可选填 SearXNG 搜索接口 HTTPS 地址"))
        note = label(tr("When enabled, models may send queries and URLs to public services.",
                        "开启后，模型可向公开服务发送查询和网址。"), "small", True)
        web_form = box(True, 8)
        web_form.add_css_class("card")
        web_form.set_sensitive(False)
        col.append(web_form)
        pref = {}
        def apply_web(value):
            if value:
                pref.update(value)
                consent.set_active(value["enabled"])
                address.set_text(value["search"])
            web_form.set_sensitive(bool(pref))
        def save_web():
            previous, enabled, url = pref["revision"], consent.get_active(), address.get_text().strip()
            web_form.set_sensitive(False)
            def saved(value):
                apply_web(value)
                note.set_text(tr("Saved", "已保存") if value else tr("Check the URL or reopen settings.", "请检查地址或重新打开设置。"))
            self.async_call(lambda: public_web.save(Store(self.root), previous, enabled, url), saved)
        def load_web():
            with Store(self.root).tx() as db:
                return public_web.settings(db)
        for child in (consent, address, note, button(tr("Save web settings", "保存联网设置"), save_web)):
            web_form.append(child)
        search.bind(publicweb=consent)
        self.async_call(load_web, apply_web)
        if (self.state or {}).get("privateFiles"):
            folder = Path(self.root) / "PrivateTasks"
            if (self.snapshot or {}).get("privateFolder"):
                folder /= uid(self.snapshot["privateFolder"])
            storage_page.append(label(tr("New Agent tasks without a project have separate folders. Files survive task deletion.",
                                         "无项目的新智能体任务各自使用独立目录，删除任务后仍保留文件。"), wrap=True))
            storage_page.append(label(str(folder), "small", True, selectable=True))
            if folder.is_dir() and folder.resolve() == folder:
                storage_page.append(button(tr("Open task files", "打开任务文件"),
                                           lambda: gio.AppInfo.launch_default_for_uri(folder.as_uri(), None), "folder-open"))
        link_title = tr("Device Link", "设备互联") + " · Beta"
        title = label(link_title, "title")
        card = box(True, 12)
        card.add_css_class("card")
        col.append(card)
        devices = box(True, 10)
        devices.add_css_class("card")
        devices.append(title)
        info = label(wrap=True, selectable=True)
        devices.append(info)

        def compare_projects():
            if dialog.get_visible() and device_page.get_mapped() and not self.closed:
                import project_compare
                project_compare.show(self, sys.modules[__name__], dialog, compare)

        compare = button(tr("Compare shared projects", "核对授权项目"), compare_projects)
        compare.set_visible(False)
        devices.append(compare)
        search.bind(**prefs.mount(self, sys.modules[__name__], dialog, card, storage_page))
        verification = button(tr("Full Access verification", "完全访问验证"),
                              lambda: access_panel.settings(self, sys.modules[__name__], dialog), "security-high")
        col.append(verification)
        search.bind(verification=verification)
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
            tr("Allow local browser connections.", "允许本机浏览器连接。")
        )
        actions = box(spacing=10)
        more = gtk.Expander(label=tr("Options", "选项"), child=actions)
        scope = web_projects.WebProjects(self, sys.modules[__name__], dialog)
        web.append(scope.expander)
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
                compare.set_visible(bool(value and value[1].get("executor") is True and value[2] > 0))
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
                title.set_text(link_title + " · " + cfg["name"])
                info.set_text(
                    tr("Online  ·  Paired devices ", "在线  ·  已配对设备 ")
                    + str(n)
                    + "\n"
                    + tr("Remote executor", "远程执行")
                    + "  "
                    + (tr("On", "已开启") if cfg["executor"] else tr("Off", "未开启"))
                    + "  ·  "
                    + tr("Device model", "设备模型")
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
            if scope.expander.get_expanded():
                scope.refresh()
            if not updating:

                def check_status(status):
                    if not updating and status != observed and dialog.get_visible():
                        update("status")

                self.async_call(lambda: self.call(action="web", mode="status"), check_status)
            return True

        glib.timeout_add(1500, sync_status)
        device_page.append(devices)
        projects = box(True, 10)
        projects.add_css_class("card")
        device_page.append(projects)
        projects.append(label(tr("Workbench projects", "工作台项目"), "title"))

        error = label(wrap=True)

        projects.append(
            button(tr("Add project", "添加项目"), lambda: self.add_project(dialog, error), "folder-new")
        )
        for item in (self.state or {}).get("projects", ()):
            line = box(spacing=8)
            line.append(label(item["name"], wrap=True, hexpand=True))
            def change(p=item):
                import native_workspace
                def finish(ok):
                    if ok:
                        dialog.close()
                        self.refresh()
                    else:
                        error.set_text(tr("Finish active tasks and check the folder.", "请先结束运行中的任务并检查目录。"))
                self.async_call(lambda: native_workspace.permission(Store(self.root), p["id"], not p["files"]), finish)
            title = tr("Revoke files and sharing", "撤销文件权限与共享") if item["files"] else tr("Allow files", "授权文件")
            line.append(button(title, change))
            projects.append(line)
        projects.append(label(tr("File access allows reading. Writes require approval. Browser sharing is separate.",
                                 "授权后模型可读取文件。写入需审批，浏览器共享单独设置。"), "small", True))
        projects.append(error)
        search.bind(web=control, sharing=scope.expander, options=more, link=devices, projects=projects)

    def use_added_project(self, origin, operation, target):
        # Only the new-task picker asked to bind the newly registered folder.
        if (not self.recovery.home() or self.recovery.blocked() or not self.input.get_mapped()
                or task_inspector.route(self) != origin or self.edit["operationID"] != operation
                or not self.scope_available(self.state, target) or (self.copy_guard and self.copy_guard())):
            return
        if self.project and (self.contents() or self.files):
            # Park an existing project's text and attachments together, under its grant.
            self.recovery.commit(target)
            return
        self.switch_home_project(target)

    def switch_home_project(self, target):
        if not self.flush(timeout=0.05):
            return
        try:
            # Another window may have changed the shared home text in the meantime.
            row = draft(Store(self.root), target, None, timeout=0.05)
            if row["revision"] != self.edit["revision"]:
                raise Reject("conflict")
        except unsent_drafts.ERRORS:
            self.recovery.error()
            return
        self._switch(target, None, False, prepared_home=row)

    def sidebar_origin(self):
        space = self.space_files
        return self.page, space.filter_source(), space.generation, self.edit and self.edit["operationID"]

    def show_registered_project(self, origin, target, path, known):
        if (self.temp or self.recovery.blocked() or not self.state or origin != self.sidebar_origin()):
            return
        try:
            store = Store(self.root)
            with store.tx(timeout=0.05) as db:
                row = binding(store, db, target)
                if row["root"] != path:
                    return
        except unsent_drafts.ERRORS:
            return
        self.expanded.add(target)
        self.sidebar()
        # Registration itself only authorizes text. Never request file access here.
        if (row["files"] and known.get(target) and target in self.space_files.permitted()):
            self.library.space(target)

    def add_project(self, dialog=None, error=None, *, for_task=False):
        if self.busy or not self.flush():
            return
        error = error if error is not None else self.banner
        sidebar = dialog is None and not for_task
        start = self.sidebar_origin() if sidebar else None
        projects = (self.state or {}).get("projects", ()) if sidebar else ()
        origin = task_inspector.route(self) if for_task else None
        operation = self.edit["operationID"] if isinstance(origin, task_inspector.Home) else None
        popup, body = self.modal(tr("Add project", "添加项目"), dialog)
        chooser = gtk.FileChooserWidget(action=gtk.FileChooserAction.SELECT_FOLDER)
        chooser.set_create_folders(False)
        body.append(chooser)
        body.append(
            label(
                tr(
                    "Text only by default. Web sharing is separate. Existing permissions stay unchanged.",
                    "默认仅允许文字任务。网页共享需另行开启。已有项目权限保持不变。",
                ),
                wrap=True,
            )
        )

        files = gtk.CheckButton(label=tr("Allow project file access for new projects", "允许新项目访问文件"))
        body.append(files)
        body.append(label(tr("The model can read project files. File changes require approval.",
                             "模型可读取项目文件，修改文件需审批。"), "small", True))

        def grant_selected():
            selected = chooser.get_file()
            if not selected or not selected.get_path():
                return
            path = selected.get_path()
            include_files = files.get_active()
            known = {p["id"]: p["files"] for p in projects if p["folder"] == path}
            allow.set_sensitive(False)

            def grant():
                store = Store(self.root)
                with store.tx() as db:
                    if sidebar:
                        # A repeated pick must not shadow an existing grant. Do not
                        # guess between identical paths or revive a stale grant.
                        rows = db.execute(
                            "SELECT grantID FROM grants WHERE peer=? AND root=?", (LOCAL, path)
                        ).fetchall()
                        if rows or known:
                            if len(rows) != 1 or set(known) != {rows[0]["grantID"]}:
                                raise Reject("conflict")
                            return binding(store, db, rows[0]["grantID"])["grantID"]
                    return store.grant(db, LOCAL, uid(), Path(path).name, path, include_files, False, workbench=True)

            def granted(g):
                if not popup.get_visible():
                    return
                popup.close()
                if g:
                    if dialog:
                        dialog.close()
                    # An earlier list read cannot include a grant just committed.
                    # Wait for a fresh desktop snapshot before selecting its exact ID.
                    if operation:
                        self.pending_project = origin, operation, g
                    elif sidebar:
                        self.show_registered_project(start, g, path, known)
                    self.refresh(invalidate=True)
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

    def review(self, still_pending=None):
        target = self.project, self.task, self.generation
        if self.page != "task" or not self.snapshot or not self.snapshot.get("pendingID"):
            return
        expected = self.snapshot["run"], self.snapshot["pendingID"]
        focus = self.win.get_focus()
        if still_pending is None:
            if self.pending_return.request or not self.inspector.allowed():
                return
            token = self.pending_return.request = object()

        def current():
            t = self.snapshot
            return (not self.closed and self.page == "task" and not self.temp
                    and target == (self.project, self.task, self.generation)
                    and t and (t.get("run"), t.get("pendingID")) == expected)

        def present(pending):
            if not current() or not self.inspector.allowed() or self.win.get_focus() != focus:
                return
            if not pending:
                self.banner.set_text(
                    tr("No pending request. Check the service and try again.", "没有待处理请求，请检查服务状态。")
                )
                return
            project = (
                next((p for p in self.state["projects"] if p["id"] == pending["project"]), None)
                if self.state
                else None
            )
            if not project and not (self.ordinary() and pending["project"] is None and pending["card"].get("pendingQuestion")):
                return
            args = dict(task=pending["task"], run=pending["run"], id=uid())
            card = pending["card"]
            q = card.get("pendingQuestion")
            card_id = q["requestID"] if q else card["pendingApproval"]["callID"]
            if (
                pending["project"] != self.project
                or pending["task"] != self.task
                or (pending["run"], card_id) != expected
                or not active_return.valid(self.root, self.snapshot, card=card)
            ):
                self.refresh()
                return
            dialog, col = self.modal(
                tr("Question", "回答问题") if q else tr("Review change", "审批变更"), height=400 if q else 600
            )
            dialog._review_can_present = lambda: current() and active_return.valid(
                self.root, self.snapshot, card=card
            )
            scope = self.project_name(project) if project else tr("No project", "无项目")
            col.append(label(scope + " · " + pending["title"], "small", True))
            if project:
                col.append(label(project["folder"], "small", True))
            choice = box(spacing=12)
            draft_key = (*target[:2], *expected)
            drafts = self.pending_return.drafts
            positions = self.pending_return.positions
            panes = [dialog.get_child()]
            keep_answer = None
            answer_controls = []
            timed_out = object()

            def lost_answer():
                if keep_answer and current() and choice.get_sensitive() and has_answer():
                    self.banner.set_text(tr("Couldn’t verify the question. Your answer wasn’t kept.",
                                            "未能核实问题，回答未保留。"))

            def watch():
                if self.closed or not dialog.get_visible():
                    return False

                def poll():
                    try:
                        return self.call(action="pending", task=pending["task"], project=pending["project"])
                    except TimeoutError:
                        return timed_out

                def checked(latest):
                    if not dialog.get_visible():
                        return
                    if latest is timed_out:
                        if (keep_answer and current() and choice.get_sensitive() and has_answer()
                                and active_return.pending_row(self, self.state)
                                and active_return.valid(self.root, self.snapshot, card=card)):
                            return  # Keep editing this exact live question. Never retry an answer.
                        latest = None
                    if (not current() or not latest or latest.get("card") != card
                            or latest["run"] != pending["run"] or latest["project"] != self.project):
                        lost_answer()
                        choice.set_sensitive(False)
                        drafts.pop(draft_key, None)
                        dialog.close()

                self.async_call(poll, checked)
                return True

            glib.timeout_add(1000, watch)
            if q:
                args["request"] = q["requestID"]
                item = q["questions"][0]
                col.append(label(item["text"], wrap=True, selectable=True))
                submit = button(tr("Submit", "提交"), lambda: dispatch(answer()), style="primary")
                submit.set_sensitive(False)
                if item["options"]:
                    buttons = []
                    for option in item["options"]:
                        radio = gtk.CheckButton()
                        if buttons and item["selectionMode"] != "multiple":
                            radio.set_group(buttons[0])
                        radio.set_child(label(option["title"], wrap=True))
                        buttons.append(radio)
                        radio.connect(
                            "toggled", lambda *_: submit.set_sensitive(any(b.get_active() for b in buttons))
                        )
                        col.append(radio)
                        answer_controls.append(radio)

                    note = gtk.Entry(placeholder_text=tr("Note (optional)", "备注（可选）"))
                    if item.get("allowNote"):
                        col.append(note)
                        answer_controls.append(note)

                    def answer():
                        return dict(
                            selected=[o["title"] for b, o in zip(buttons, item["options"]) if b.get_active()],
                            note=note.get_text().strip(),
                        )
                else:
                    field = gtk.Entry(placeholder_text=tr("Answer without secrets", "请输入回答，不要填写凭据"))
                    field.connect("changed", lambda *_: submit.set_sensitive(bool(field.get_text().strip())))
                    col.append(field)
                    answer_controls.append(field)
                    answer = field.get_text
                if item.get("answerSensitivity") == "ordinary":
                    entry = note if item["options"] else field
                    saved = drafts.pop(draft_key, None)
                    if saved and saved[0] == item:
                        if item["options"]:
                            for option, radio in zip(item["options"], buttons):
                                radio.set_active(option["id"] in saved[1])
                        entry.set_text(saved[2])
                        if saved[3]:
                            self.library.focus_filter(entry, saved[3])

                    col.append(label(tr("Closing the main window clears unsent answers.",
                                        "关闭主窗口会清除未提交的回答。"), "small", True))
                    discard = None

                    def has_answer():
                        return bool(entry.get_text() or (item["options"] and any(b.get_active() for b in buttons)))

                    def edited(*_):
                        nonlocal discard
                        if discard is not None:
                            col.remove(discard)
                            discard = None
                            feedback.set_text("")
                            feedback.set_focusable(False)

                    entry.connect("changed", edited)
                    if item["options"]:
                        for radio in buttons:
                            radio.connect("toggled", edited)

                    def warn():
                        nonlocal discard
                        if discard is not None:
                            return

                        def abandon():
                            if discard is action and dialog.get_visible() and choice.get_sensitive():
                                choice.set_sensitive(False)
                                dialog.close()

                        feedback.set_text(tr("This answer can’t be kept. Edit it or discard it to close.",
                                             "此回答无法暂存。请修改，或放弃回答并关闭。"))
                        action = discard = button(tr("Discard Answer and Close", "放弃回答并关闭"),
                                                  abandon, style="destructive-action")
                        col.append(action)
                        feedback.set_focusable(True)
                        feedback.grab_focus()

                    def keep_answer():
                        ids = {o["id"] for o, b in zip(item["options"], buttons)
                               if b.get_active()} if item["options"] else set()
                        text = entry.get_text()
                        if ((ids or text) and len(text.encode()) <= (2048 if item["options"] else 8192)
                                and local_reading.visible(text) == text):
                            # Resume editing only if this field still owned focus on dismissal.
                            mark = None
                            if text and dialog.get_focus() == entry.get_delegate():
                                mark = self.library.bookmark(entry)
                            drafts[draft_key] = (item, ids, text, mark)
                        elif ids or text:
                            warn()
                            return False
                        return True
                choice.append(submit)
            else:
                approval = card["pendingApproval"]
                args["call"] = approval["callID"]
                col.append(label(approval["workspaceName"] + " / " + approval["path"], "title", True))
                col.append(
                    label(
                        tr("List names in this folder", "查看此文件夹内的名称")
                        if approval["toolName"] == "files.list" else
                        tr("Create file", "新建文件")
                        if approval["toolName"] == "files.create"
                        else approval["reason"],
                        wrap=True,
                    )
                )

                risk = (tr("Low risk · list names only", "低风险 · 仅读取名称") if not approval["changesState"]
                        else tr("Creates a file", "写入风险 · 新建文件") if approval["toolName"] == "files.create"
                        else tr("Replaces existing content", "覆盖风险 · 将替换现有内容"))
                col.append(label(risk, "small", True))
                if approval.get("review"):
                    message = {"allow": tr("Reviewer recommends allowing", "审批模型建议允许"),
                               "deny": tr("Reviewer recommends declining", "审批模型建议拒绝")}
                    col.append(label(message.get(approval["review"], tr("Reviewer unavailable or undecided. Review manually.",
                                                                      "审批模型未给出结论，请人工核对。")), wrap=True))

                def copy_review(value):
                    if not dialog.get_visible() or not choice.get_sensitive():
                        return
                    if not current() or not active_return.valid(self.root, self.snapshot, card=card):
                        dialog.close()
                        self.refresh()
                        return
                    self.win.get_clipboard().set(value)
                    feedback.set_text(tr("Copied", "已复制"))

                for key, heading, copy_title in (
                    ("previousText", tr("Original", "原文"), tr("Copy original", "复制原文")),
                    ("text", tr("New content", "新内容"), tr("Copy new content", "复制新内容")),
                ):
                    if key not in approval:
                        continue
                    value = approval[key]
                    if len(value) <= 512 and len(value.splitlines()) <= 8:
                        col.append(label(heading, "section"))
                        col.append(label(value, "card", True, selectable=True))
                        continue
                    # Keep both complete snapshots reachable without paging through the first one.
                    heading_row = box(spacing=8)
                    heading_row.append(label(heading, "section", hexpand=True))
                    heading_row.append(label(tr("Scroll to review", "滚动查看"), "small"))
                    if local_reading.visible(value):
                        heading_row.append(button(copy_title, lambda v=value: copy_review(v), "edit-copy"))
                    col.append(heading_row)
                    view = gtk.TextView(
                        editable=False, cursor_visible=False, monospace=True, wrap_mode=gtk.WrapMode.WORD_CHAR
                    )
                    view.get_buffer().set_text(value)
                    pane = scroll(view)
                    pane.set_vexpand(False)
                    pane.set_min_content_height(135)
                    col.append(pane)
                    panes.append(pane)
                choice.append(button(tr("Deny", "拒绝"), lambda: dispatch(None, "deny")))
                if approval.get("canAllow"):
                    choice.append(button(tr("Allow once", "仅允许一次"), lambda: dispatch(None, "allow")))
            feedback = label(wrap=True)
            col.append(choice)
            col.append(feedback)

            # Track the outer question/review and each long text independently.
            # Never retain approval text or key a position by the task title.
            saved_position = positions.pop(draft_key, None)
            if not q or keep_answer:
                version = digest(encode(card))

                def reading():
                    return dialog.get_visible() and choice.get_sensitive() and current()

                if saved_position and saved_position[0] == version:
                    for pane, offset in zip(panes, saved_position[1]):
                        if offset > 0:
                            history_panel.ScrollRestore(sys.modules[__name__], pane).schedule(pane, reading, offset)

                def remember(*_):
                    if (choice.get_sensitive() and current()
                            and active_return.valid(self.root, self.snapshot, card=card)):
                        if keep_answer and not keep_answer():
                            return True
                        offsets = tuple(pane.get_vadjustment().get_value() for pane in panes)
                        if any(offset > 0 for offset in offsets):
                            positions[draft_key] = (version, offsets)
                        self.pending_return.prune()
                        if keep_answer and draft_key not in drafts:
                            lost_answer()
                    else:
                        lost_answer()
                    return False

                dialog.connect("close-request", remember)

            def dispatch(answer, decision=None):
                if not dialog.get_visible() or not choice.get_sensitive():
                    return
                if keep_answer:
                    edited()
                choice.set_sensitive(False)
                if not current() or not active_return.valid(self.root, self.snapshot, card=card):
                    dialog.close()
                    self.refresh()
                    return

                # The submitted answer is a snapshot. Do not accept edits that
                # would disappear when its acknowledgement closes this dialog.
                for control in answer_controls:
                    control.set_sensitive(False)

                def finish(reply):
                    if reply:
                        dialog.close()
                    elif dialog.get_visible():
                        if q and (not current() or not active_return.valid(self.root, self.snapshot, card=card)):
                            dialog.close()
                            self.refresh()
                            return
                        for control in answer_controls:
                            control.set_sensitive(True)
                        feedback.set_text(
                            tr("Not accepted. Check the current request.", "未接受，请核对当前请求。")
                        )
                        choice.set_sensitive(True)
                    self.refresh()

                self.async_call(
                    lambda: self.call(action="resolve", args=dict(**args, decision=decision), answer=answer),
                    finish,
                )

        def read():
            pending = self.call(action="pending", task=target[1], project=target[0])
            return pending, self.call(action="desktop") if still_pending else None

        def finish(result):
            pending, state = result or (None, None)
            if still_pending:
                if not still_pending(state):
                    return
            else:
                if self.pending_return.request is not token:
                    return
                self.pending_return.request = None
            present(pending)

        self.async_call(read, finish)


if __name__ == "__main__":
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    sys.exit(main())
