#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native GTK application. The only task transport is the owner's Unix socket."""

import argparse
import os
import resource
import sqlite3
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "Device"))
sys.path.insert(0, str(HERE.parent / "Tools"))
sys.path.insert(0, str(HERE))
from host import query
import active_return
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
from store import Reject, Store, uid
from workbench import LOCAL, draft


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
    args.preferences = prefs.load(args.state_root)
    zh = prefs.language(args.preferences, args.language, GLib.get_language_names()[0]) == "zh"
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
            action.connect("activate", lambda *_, fn=invoke: fn())
            self.win.add_action(action)
            app.set_accels_for_action("win." + name, ["<Primary>" + key])
        self.win.connect("close-request", self.close)
        self.closed = False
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
        shell = box()
        self.win.set_child(shell)
        self.rail = box(True, width_request=220, hexpand=False)
        self.rail.add_css_class("rail")
        self.rail.add_css_class("workspace-rail")
        shell.append(self.rail)
        frame = box()
        head = box(height_request=52, width_request=220, hexpand=False)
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
        shell.append(main)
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
        self.projects_button = button(tr("Projects", "工作区"), self.show_projects, "folder", only=True)
        self.inspect_button = button(tr("Task files", "任务文件"), self.toggle_inspector, "folder-open", only=True)
        bar.append(self.projects_button)
        bar.append(self.inspect_button)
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
        self.archived = False
        self.lookup = 0
        self.center_pages = []
        self.center_key = self.center_return = self.center_pending = None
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
            width = main.get_width()
            if width <= 0:
                return True
            shown = self.page == "task" and self.inspector_open
            narrow = shown and width < 760
            key = (width, shown, narrow, self.page)
            if key != self.layout_key:
                self.body.set_visible(not narrow)
                self.inspector.stack.set_visible(shown)
                self.compact_detail = narrow
                self.layout_key = key
                self.header()
            if shown and self.snapshot and self.snapshot.get("pendingID"):
                self.pending_return.sync()
            else:
                self.pending_return.clear()
            if shown and not narrow:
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
        self.answer_row = message_menu.regular(self, sys.modules[__name__], self.answer, "answer")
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
        if self.temp:
            self.temp.discard()
        if not self.busy:
            self.flush()
        self.closed = True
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
        if self.saved_selection and self.saved_selection[0] == self.edit["operationID"]:
            updated["cursor"], updated["anchor"] = self.saved_selection[1:]
        return updated

    def flush(self, *, timeout=3):
        if self.edit is None:
            return True
        updated = self.draft_values()
        # Undoing or retyping identical text can leave a fresh operation ID
        # even when the editor and selection match the stored draft.
        if updated == self.edit and self.edit["operationID"] == self.persisted_operation:
            return True
        try:
            self.edit = draft(Store(self.root), self.project, self.task, updated, timeout=timeout)
            self.persisted_operation = self.edit["operationID"]
            return True
        except (OSError, ValueError, Reject, sqlite3.Error):
            self.banner.set_text(tr("Draft not saved. Copy it before leaving.", "草稿未保存，离开前请先复制。"))
            return False

    def load_draft(self, *, moved=False, prepared_home=None):
        self.files = []
        self.task_mode = "agent"
        self.mode = "enqueue"
        self.edit = None
        try:
            if prepared_home is None:
                row = draft(Store(self.root), self.project, self.task)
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
        if not self.task and self.buf.get_has_selection() and row["cursor"] != row["anchor"]:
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

    def refresh(self):
        if self.closed:
            return False
        if self.loading or self.busy:
            return True
        self.loading = True
        target = (self.project, self.task, self.generation)

        last_binding = self.state and self.state.get("modelBinding")
        review = self.earlier.review()
        previous = self.snapshot

        def read():
            state = self.call(action="desktop")
            detail = (
                self.call(action="compose", mode="read", task=target[1])
                if target[1] and self.scope_available(state, target[0])
                else None
            )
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
            return state, detail, model, not review or (detail and review[0]())

        def finish(value):
            self.loading = False
            if self.busy or target != (self.project, self.task, self.generation):
                self.refresh()
                return
            if value:
                state, detail, model, valid = value
                if review:
                    review[1](valid)
                if model is not None:
                    self.model_name = model
                if self.state == state and self.snapshot == detail and self.edit is not None:
                    self.plan_actions.awaiting = None
                    self.recovery.sync()
                    self.inspector.sync()
                    return
                for item in state["tasks"]:
                    # Older daemons do not publish native thread actions.
                    item.setdefault("pinned", False)
                self.state, self.snapshot = state, detail
                self.space_files.invalidate()
                self.task_files.invalidate()
                if self.inspector_open and not self.inspector.bound and self.project not in self.task_files.permitted():
                    self.close_inspector()
                if (
                    detail
                    and self.page == "task"
                    and detail["nextTask"]
                    and not self.earlier.origin
                    and not self.reading_history
                    and not getattr(self, "schedule_window", None)
                    and not self.contents()
                    and not self.composing
                ):
                    latest = next(
                        (
                            v["id"]
                            for v in state["tasks"]
                            if v["thread"] == detail["thread"] and v["projectID"] == self.project
                        ),
                        None,
                    )
                    if latest and latest != self.task:
                        self.select(self.project, latest)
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
                self.flush()
                self.files = []
                self.model_name = ""
                self.state = self.snapshot = self.edit = None
                self.space_files.invalidate()
                self.task_files.invalidate()
                self.close_inspector()
                self.buf.set_text("")
            self.sidebar()
            self.render()
            self.plan_actions.recovered()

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
        live = not self.task or self.snapshot and (self.snapshot["canStop"] or self.snapshot.get("follow"))
        self.send.set_sensitive(
            bool(
                self.state
                and self.scope_available(self.state, self.project)
                and (self.project is not None or not self.files)
                and not self.state.get("setup")
                and self.current_task_mode() in self.task_modes()
                and not (self.snapshot or {}).get("recoveringAnswer")
                and not (self.snapshot or {}).get("goal")
                and (not self.goals.creating or self.goals.available())
                and self.edit
                and live
                and not self.busy
                and not self.composing
                and self.contents().strip()
            )
        )

    def preedit(self, _input, text):
        self.composing = bool(text)
        if self.snapshot and self.snapshot.get("failedPrompt"):
            self.sync_failed()
        self.enable()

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

    def remember(self):
        if self.page == "task":
            if self.task and not self.earlier.remember() and not self.reader.origin:
                self.positions[self.task] = self.feed.get_vadjustment().get_value()
            if self.edit:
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
        if self.busy or not self.flush():
            return
        if page != "temporary" and self.temp:
            self.temp.discard()
        if page != self.page:
            self.running.cancel()
            self.center_return = self.center_pending = None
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
        task = self.task

        def restore():
            if not self.closed and self.page == "task" and self.task == task and task in self.positions:
                self.feed.get_vadjustment().set_value(self.positions[task])
            return False

        glib.timeout_add(120, restore)

    def open_space(self, project=None):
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

    def close_inspector(self):
        self.pending_return.clear()
        self.inspector.reset()
        self.inspector_open = False
        self.task_files.reset()
        self.layout_key = None

    def toggle_inspector(self):
        if self.page != "task" or not self.inspector.allowed() or not self.flush():
            return
        if self.inspector_open and not self.inspector.bound:
            self.close_inspector()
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
                self.close_inspector()
            elif self.center_return:
                self.navigate("center")
        else:
            self.navigate("task")

    def space_root(self, name):
        self.root_button.get_child().get_last_child().set_text(name or tr("Choose a project", "选择项目"))

    def header(self):
        self.running.sync()
        self.recovery.sync()
        task = self.page == "task"
        space = self.page in ("files", "tools")
        self.sections.set_visible(space)
        self.root_button.set_visible(self.page == "files")
        self.title.set_visible(not space)
        self.back.set_visible(bool(task and (self.compact_detail or self.center_return) or self.page=="creative"))
        self.projects_button.set_visible(task and not self.task and not self.project)
        state = self.state or {}
        self.temporary_button.set_visible(bool(
            task and not self.task and not self.compact_detail and state.get("temporaryChat") is True
        ))
        self.temporary_button.set_sensitive(bool(state and not self.busy and not state.get("setup")))
        if self.temp:
            self.title.set_text(tr("Temporary Chat", "临时聊天"))
            self.temp.enable()
        self.inspector.sync()
        self.inspect_button.set_visible(
            task and not self.task and not self.compact_detail and self.project in self.task_files.permitted()
        )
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
                self.library.menu(task=task)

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
            if more.get_mapped() and more.is_sensitive() and not self.busy:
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
        item = button(tr("More", "更多"), lambda: self.library.menu(**target), "view-more", only=True)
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
            self.goals.creating = mode == "goal"
            if not self.goals.creating and mode != self.task_mode:
                self.task_mode = mode
                self.edit["operationID"] = uid()
                self.flush()
            self.render()
            dialog.close()

        hints = {
            "agent": tr("Text only. No files or commands.", "仅文字，不访问文件或执行命令。")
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
        dialog, items = self.modal(tr("Permissions", "权限"), height=300, width=440)
        p = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.project), None)
        if p:
            items.append(label(self.project_name(p), "title"))
        if self.ordinary():
            items.append(label(tr("No project", "无项目"), "title"))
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
                tr("File changes require approval. Shell is off.", "文件变更需审批，未开放终端。")
                if p and p["files"]
                else tr("Text tasks only. No file or shell access.", "仅文字任务，不能访问文件或终端。"),
                wrap=True,
            )
        )
        items.append(
            button(tr("Workbench projects", "工作台项目"), lambda: (dialog.close(), self.settings(2)), "folder")
        )

    def choose_attachment(self):
        if not self.state or self.busy or self.task:
            return
        if not self.project:
            self.pick_project(attach=True)
            return
        for p in self.state["projects"]:
            if p["id"] == self.project and p["files"]:
                self.attachments(p)

    def pick_project(self, attach=False):
        if self.busy or not self.state or not self.flush():
            return
        if self.task:
            if not attach and self.project in self.task_files.permitted() and (
                not self.inspector_open or self.inspector.bound
            ):
                self.toggle_inspector()
            return
        dialog, col = self.modal(tr("Choose a project", "选择项目"), height=380)

        def choose(pid):
            dialog.close()
            self.select(pid)
            if attach and self.project == pid:
                self.choose_attachment()

        if not attach and self.project is not None and self.scope_available(self.state, None):
            col.append(button(tr("No project", "无项目"), lambda: choose(None), "dialog-information"))
        projects = [p for p in self.state["projects"] if not attach or p["files"]]
        if attach and not projects:
            col.append(label(tr("No projects allow file access.", "暂无允许访问文件的项目。"), wrap=True))
        for p in projects:
            col.append(button(self.project_name(p), lambda pid=p["id"]: choose(pid), "folder"))
            col.append(label(p["folder"], "small", True))

        if not attach:
            col.append(
                button(tr("Add project", "添加项目"), lambda: (dialog.close(), self.add_project()), "folder-new")
            )

    def expand(self, project):
        self.expanded.symmetric_difference_update({project})
        self.sidebar()

    def sidebar(self):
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
        self.center_pages.clear()
        self.archived = False
        self.center_find.set_text("")
        self.search.set_text("")
        self.navigate("center")
        self.refresh()

    def filter_center(self,archived):
        self.archived=archived
        self.show_overview()

    def cancel_lookup(self, *_):
        self.lookup += 1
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
            self.select(task["projectID"], task["id"], history=True)
            if self.page != "task" or self.project != task["projectID"] or self.task != task["id"]:
                return
            self.center_return = True
            self.header()
            if task.get("match"):
                self.center_pending = (task, query)
                self.locate_center_hit()

        self.async_call(lambda: local_reading.center_current(self.root, task), checked)

    def locate_center_hit(self):
        if self.center_pending and self.page == "task" and self.snapshot:
            item, query = self.center_pending
            self.center_pending = None
            if local_reading.same_head(item, self.snapshot) and not self.reader.origin:
                self.reader.show(query, item["match"], center=item)

    def show_overview(self):
        self.cancel_lookup()
        self.selection.start()
        version = self.lookup
        for index, b in enumerate(self.filters):
            (b.add_css_class if index == self.archived else b.remove_css_class)("selected")
        if not self.state:
            self.selection.finish()
            return
        query = self.center_find.get_text().strip()
        names = {p["id"]: self.project_name(p) for p in self.state["projects"]
                 if not self.center_scope or self.center_scope == p["id"]}
        if self.center_scope is None and self.scope_available(self.state, None):
            names[None] = tr("No project", "无项目")
        key = (self.selection.scope, frozenset(names.items()))
        if key != self.center_key:
            self.center_key = key
            self.center_pages.clear()
        if not query and len(self.state["tasks"]) < 100 and not self.center_pages:
            self.render_overview(self.state["tasks"], version)
            return
        cursor = self.center_pages[-1] if self.center_pages else None
        archived, status = self.archived, self.selection.key
        if len(query) > 256:
            self.overview.append(label(tr("Use up to 256 characters.", "请输入不超过 256 个字符。"), "small"))
            self.selection.finish()
            return
        self.overview.append(label(tr("Searching…", "正在查找…"), "small"))

        def show(data):
            if not self.center_current(version):
                return
            clear(self.overview)
            if not data:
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
                        self.show_overview()
                        self.overview_scroll.get_vadjustment().set_value(0)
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
                text.append(label(project, "small"))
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
                self.selection.add(actions, entry, task)
                if self.archived and not self.selection.editing:
                    def restore(t=task):
                        if self.center_current(version):
                            self.selection.restore_one(t)
                    restore_button = button(tr("Restore", "恢复"), restore)
                    restore_button.set_sensitive(bool(task_selection.snapshot(task)))
                    actions.append(restore_button)
                self.row_actions(actions, task, overview=True)
                card.append(actions)
        self.selection.finish()
        if not any(grouped.values()):
            if paged:
                self.overview.append(label(tr("No matches on this page", "本页没有匹配的任务"), "section"))
                return
            if self.selection.key or q:
                self.overview.append(label(tr("No matching tasks","没有匹配的任务"),"section"))
                return
            self.overview.append(label(tr("No archived tasks","暂无归档任务") if self.archived else tr("No tasks yet","暂无任务"),"section"))
            if not self.archived:
                self.overview.append(button(tr("New task","新建任务"),lambda:self.select(self.center_scope),"document-new"))

    def select(self, project, task=None, *, history=False):
        if self.busy or not self.flush():
            return
        self._switch(project, task, history)

    def _switch(self, project, task, history, prepared_home=None):
        if getattr(self, "running", None):
            self.running.cancel()
        self.center_return = self.center_pending = None
        if self.page == "center":
            self.cancel_lookup()
        if self.temp:
            self.temp.discard()
        if (project, task) == (self.project, self.task) and self.page != "task":
            self.navigate("task")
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
        self.restore_scroll()
        self.refresh()

    def editor(self):
        dialog, col = self.modal(tr("Edit draft", "编辑草稿"))
        editor = gtk.TextView(buffer=self.buf, wrap_mode=gtk.WrapMode.WORD_CHAR)
        col.append(scroll(editor))
        done = button(tr("Done", "完成"), dialog.close, style="primary")
        done.set_halign(gtk.Align.END)
        col.append(done)
        editor.grab_focus()

    def render(self):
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
            self.last_past = past_key
            clear(self.past)
            for turn in past:
                history_panel.add_turn(
                    self, sys.modules[__name__], self.past, turn,
                    lambda cid: self.select(self.project, cid, history=True),
                )
            self.past.set_visible(bool(past))
            if past and self.task not in self.positions:
                target = self.task

                def latest():
                    if self.page != "task" or target != self.task:
                        return False
                    adjustment = self.feed.get_vadjustment()
                    adjustment.set_value(adjustment.get_upper())
                    return False

                glib.timeout_add(80, latest)
        scope = next((p for p in (self.state or {}).get("projects", []) if p["id"] == self.center_scope), None)
        self.find_tasks.set_visible(bool(self.page=="task" and t and not self.compact_detail))
        self.all_tasks.set_visible(bool(self.center and self.center_scope))
        self.title.set_text(
            (self.center_name + (" · " + self.project_name(scope) if scope else ""))
            if self.center
            else " ".join(t["title"].split())
            if t
            else tr("New task", "新建任务")
        )
        self.prompt_row.set_visible(bool(t and t["prompt"]))
        self.answer_row.set_visible(bool(t and t["answer"]))
        self.prompt.set_text(t["prompt"] if t else "")
        self.answer.set_text(t["answer"] if t else "")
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
            self.phase.set_text(names[status] if zh else status.capitalize())
            if t.get("goal"):
                self.phase.set_text(tr("Read-only check", "只读核查") if t["goal"].get("review") else "")
            if status == "waiting":
                self.actions.append(
                    button(
                        tr("Answer", "回答问题")
                        if t.get("pending") == "question"
                        else tr("Review change", "审批变更"),
                        self.review,
                        "dialog-question",
                        "primary",
                    )
                )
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
        self.policy.set_visible(bool(self.state and mode != "chat"))
        self.policy.set_sensitive(not self.busy)
        live = bool(t and t["canStop"] and not goal)
        recovering = bool(t and t.get("recoveringAnswer"))
        self.controls(project, live and not recovering)
        self.halt.set_visible(live)
        self.halt.set_sensitive(live and not self.busy)
        editable = not self.task or live or bool(t and t.get("follow")) or bool(goal)
        self.composer.set_visible(editable or bool(self.contents()))
        self.input.set_editable(bool(self.edit and editable and not (goal_mode and self.busy)))
        self.enlarge.set_visible(editable)
        self.enlarge.set_sensitive(bool(self.edit and not self.busy))
        guiding = self.mode == "guide"
        live_title = tr("Guide this run", "追加指引") if guiding else tr("Queue next turn", "排队发送下一轮")
        self.hint.set_text(
            tr("Describe your goal", "描述你的目标") if self.goals.creating
            else tr("Draft", "草稿") if goal
            else live_title
            if live and not recovering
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

    def switch_mode(self):
        if self.busy or not self.task or not self.edit:
            return
        self.mode = "guide" if self.mode == "enqueue" else "enqueue"
        self.overrides[self.task] = self.mode
        self.changed()
        self.render()

    def attachments(self, project):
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

        def mode(selecting):
            path.set_visible(not selecting)
            confirm.set_visible(not selecting)

        def browse(folder):
            nonlocal serial
            token = serial = object()
            mode(False)
            clear(entries)
            clear(tools)
            path.set_text("")
            feedback.set_text("")

            def live():
                return (dialog.get_visible() and token is serial and owner == self.project
                        and self.task is None and generation == self.generation)

            def done():
                dialog.close()
                self.render()

            def show(response):
                if not live():
                    return
                if not response:
                    feedback.set_text(tr("Folder unavailable", "无法打开文件夹"))
                    return
                batch = None
                if attachment_selection.allowed(self, owner) and response["selection"][3]:
                    batch = attachment_selection.Selection(
                        self, sys.modules[__name__], response["selection"], feedback, live, done, mode
                    )
                    tools.append(batch.bar)
                if folder:
                    entries.append(button(folder, lambda: browse(folder.rpartition("/")[0]), "go-up"))
                for entry in response["entries"]:
                    name = entry["name"]
                    full = (folder + "/" if folder else "") + name
                    if entry["folder"]:
                        entries.append(button(name, lambda f=full: browse(f), "folder"))
                    elif batch:
                        entries.append(batch.row(full, name, lambda f=full: path.set_text(f)))
                    else:
                        entries.append(button(name, lambda f=full: path.set_text(f), "text-x-generic"))

            def load():
                reply = self.call(action="compose", mode="browse", projectID=owner, folder=folder)
                return attachment_selection.listing(self.root, owner, folder, reply)

            self.async_call(load, show)

        def add():
            if not confirm.get_visible() or not confirm.get_sensitive():
                return
            token = serial
            file = path.get_text()
            confirm.set_sensitive(False)

            def finish(meta):
                if not dialog.get_visible() or self.project != owner or self.task or not self.edit:
                    return
                if token is not serial or not confirm.get_visible() or path.get_text() != file:
                    confirm.set_sensitive(True)
                    return
                if (
                    not meta
                    or any(f["path"] == file for f in self.files)
                    or sum(f["size"] for f in self.files) + meta["size"] > 65536
                ):
                    feedback.set_text(
                        tr(
                            "Choose a different project text file (32 KiB each, 64 KiB total).",
                            "请检查文件与权限，文本每份不超过 32 KiB，合计不超过 64 KiB。",
                        )
                    )
                    confirm.set_sensitive(True)
                    return
                self.files.append(meta)
                self.changed()
                dialog.close()
                self.render()

            self.async_call(lambda: self.call(action="compose", mode="attach", projectID=owner, path=file), finish)

        confirm = button(tr("Add", "添加"), add, style="primary")
        confirm.set_halign(gtk.Align.END)
        col.append(confirm)
        browse("")

    def restore_draft(self):
        if self.busy or self.task or not self.edit or not self.edit.get("legacy") or not self.flush():
            return
        if self.contents() or self.files:
            self.banner.set_text(
                tr("Clear the current draft before restoring.", "请先处理当前文字和附件，再恢复旧草稿。")
            )
            return
        try:
            draft(Store(self.root), self.project, None, restore=self.edit)
        except (OSError, ValueError, Reject, sqlite3.Error):
            self.banner.set_text(
                tr("Project or draft changed. Reopen the project.", "项目或草稿已变化，请重新打开项目。")
            )
            return
        self.load_draft()
        self.render()
        self.input.grab_focus()

    def controls(self, project, live):
        self.strategy.set_visible(live)
        self.strategy.set_sensitive(not self.busy)
        self.strategy.set_label(tr("Queue", "排队") if self.mode == "enqueue" else tr("Guide", "引导"))
        self.attach.set_visible(not self.task)
        self.attach.set_sensitive(
            bool(self.edit and not self.busy and len(self.files) < 4 and (not project or project["files"]))
        )
        draft_attachment.menu(self.task_files)
        clear(self.chips)
        if project and not self.task and self.edit and self.edit.get("legacy"):
            restore = button(
                tr("Restore previous project draft", "恢复旧项目草稿"), self.restore_draft, "edit-undo"
            )
            restore.set_sensitive(not self.busy)
            self.chips.append(restore)
        for index, file in enumerate(self.files):
            draft_attachment.chip(self, sys.modules[__name__], index, file)
        clear(self.upcoming)
        t = self.snapshot or {}
        queue = t.get("backlog", [])
        generation = self.generation
        if queue:
            self.upcoming.append(label(tr("Queued", "待发送") if live else tr("Not sent", "未发送"), "section"))
        for i, item in enumerate(queue):
            row = box(spacing=3)
            row.append(label(" ".join(item["text"].split()), hexpand=True))

            def add(name, mode, icon, entry=item, owner=row):
                def command():
                    if (
                        self.busy or self.temp or self.page != "task" or self.generation != generation
                        or owner.get_parent() != self.upcoming or self.snapshot != t
                        or self.task != t["id"] or self.project != t["projectID"]
                    ):
                        return
                    data = dict(
                        mode=mode,
                        task=t["id"],
                        run=t["run"],
                        projectID=t["projectID"],
                        revision=t["revision"],
                        item=entry["id"],
                        operationID=uid(),
                    )
                    if mode == "edit":
                        dialog, col = self.modal(tr("Edit queued message", "编辑待发消息"), height=320)
                        editor = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR)
                        buf = editor.get_buffer()
                        buf.set_text(entry["text"])
                        col.append(scroll(editor))

                        def save():
                            data["text"] = buf.get_text(*buf.get_bounds(), False)
                            if data["text"].strip() and self.task == t["id"] and not self.busy:
                                dialog.close()
                                self.mutate(lambda: self.call(action="compose", **data))

                        confirm = button(tr("Save", "保存"), save, style="primary")
                        confirm.set_halign(gtk.Align.END)
                        col.append(confirm)
                    else:
                        self.mutate(lambda: self.call(action="compose", **data))

                row.append(button(name, command, icon, only=True))

            if live:
                add(tr("Edit", "编辑"), "edit", "document-edit")
                if i > 0:
                    add(tr("Move up", "上移"), "up", "go-up")
                if i + 1 < len(queue):
                    add(tr("Move down", "下移"), "down", "go-down")
                if i > 0 and t.get("queueFront"):
                    add(tr("Move to front", "移到队首"), "front", "go-top")
                add(tr("Guide now", "转为当前运行指引"), "promote", "go-next")
            add(tr("Remove", "移除"), "remove", "window-close")
            self.upcoming.append(row)
        for item in t.get("guidance", []):
            pending = box()
            pending.append(
                label(
                    (tr("Pending guidance · ", "待传递指引 · ") if live else tr("Not sent · ", "未发送 · "))
                    + item["text"],
                    "small",
                    True,
                    hexpand=True,
                )
            )
            if live:

                def demote(key=item["id"]):
                    if self.busy or self.snapshot != t:
                        return
                    data = dict(
                        mode="demote",
                        task=t["id"],
                        run=t["run"],
                        projectID=t["projectID"],
                        revision=t["revision"],
                        item=key,
                        operationID=uid(),
                    )
                    self.mutate(lambda: self.call(action="compose", **data))

                pending.append(button(tr("Return to queue", "移回队列"), demote, "list-add", only=True))
            self.upcoming.append(pending)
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
            data["files"] = self.files.copy()
            self.mutate(lambda: self.call(action="compose", mode="start", **data), data)

    def stop(self):
        if (self.snapshot or {}).get("goal"):
            self.goals.open("stop", self.goals.bound)
            return
        if self.task and self.snapshot and self.snapshot["canStop"] and not self.busy:
            path = "/api/tasks/" + self.task + "/stop"
            data = dict(operationID=uid())
            if self.snapshot.get("recoveringAnswer"):
                data["run"] = self.snapshot["run"]
            task = self.task

            def cancel():
                # The stop reply has the compact API shape. Only a fresh native
                # snapshot has the thread, mode and original review identifiers.
                self.api(path, data)
                return self.call(action="compose", mode="read", task=task)

            self.mutate(cancel)

    def mutate(self, work, sent=None):
        self.busy = True
        self.generation += 1
        self.render()

        def finish(t):
            self.busy = False
            if t and t["projectID"] == self.project:
                if sent:
                    if self.edit["operationID"] == sent["operationID"]:
                        self.edit = None
                        self.buf.set_text("")
                    else:
                        # Keystrokes after send belong to this editor, not the submitted revision.
                        self.files = []
                        self.edit.update(revision=None, content="", anchor=0, cursor=0, files=[])
                        self.flush()
                    if not self.edit or self.task:
                        self.task = t["id"]
                        self.snapshot = t
                        if self.edit is None:
                            self.load_draft()
                    else:
                        self.snapshot = None
                else:
                    self.snapshot = t
                    self.flush()
            else:
                self.flush()
            self.render()
            self.sidebar()
            if not t:
                self.banner.set_text(tr("Not confirmed. Check recent tasks.", "未收到确认，请查看最近任务。"))
            self.refresh()

        self.async_call(work, finish)

    def modal(self, title, parent=None, height=600, *, panel=None, width=680):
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
        if parent is None and self.page == "task" and self.edit and self.buf.get_has_selection():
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
        keys = gtk.EventControllerKey()
        keys.connect(
            "key-pressed", lambda _, key, *args: (dialog.close() or True) if key == gdk.KEY_Escape else False
        )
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
            secret.set_property("placeholder-text", tr("For this service session only", "仅本次服务运行期间有效"))
            auth = gtk.CheckButton(
                label=tr("Use a temporary API key", "使用临时密钥"),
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
                        tr(" · Key in memory", " · 已临时保存密钥")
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
            model.connect("changed", clear_secret)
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
                    if auth.get_active() and not secret.get_text():
                        error.set_text(
                            tr(
                                "Enter the key again or turn off temporary authentication.",
                                "请重新输入密钥，或关闭临时认证。",
                            )
                        )
                        secret.grab_focus()
                        return
                    payload.update(
                        provider=names[protocol.get_selected()],
                        baseUrl=endpoint.get_text().strip(),
                        model=model.get_text().strip(),
                        key=secret.get_text() if auth.get_active() else "",
                    )
                clear_secret()
                saving = True
                dialog.get_child().set_sensitive(False)

                def change():
                    try:
                        self.call(**payload)
                        return "saved"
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
                    if result == "busy":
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
        if self.busy or not self.snapshot or not self.edit or not self.input.get_editable():
            return
        combined = (self.contents() + "\n" if self.contents() else "") + (self.snapshot["prompt"] if value is None else value)
        if len(combined.encode()) > 16384:
            self.banner.set_text(tr("Draft too long", "草稿过长"))
            return
        self.buf.set_text(combined)
        self.buf.place_cursor(self.buf.get_end_iter())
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
            if (
                not self.closed and self.page == "task" and self.edit and self.input.get_mapped()
                and before == (self.page, self.task, self.project, self.generation)
                and not self.busy and not self.composing
            ):
                self.input.grab_focus()

        dialog.connect("unrealize", return_focus)
        self.providers(dialog, model_page, search)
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
        search.bind(**prefs.mount(self, sys.modules[__name__], dialog, card, storage_page))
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
        projects.append(error)
        search.bind(web=control, sharing=scope.expander, options=more, link=devices, projects=projects)

    def add_project(self, dialog=None, error=None):
        if self.busy or not self.flush():
            return
        error = error if error is not None else self.banner
        popup, body = self.modal(tr("Add project", "添加项目"), dialog)
        chooser = gtk.FileChooserWidget(action=gtk.FileChooserAction.SELECT_FOLDER)
        chooser.set_create_folders(False)
        body.append(chooser)
        body.append(
            label(
                tr(
                    "Allow desktop text tasks. Share separately in WebUI settings.",
                    "允许桌面文字任务。网页共享需在 WebUI 设置中另行开启。",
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
                    if dialog:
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

    def review(self, still_pending=None):
        target = self.project, self.task, self.generation
        if not self.snapshot or not self.snapshot.get("pendingID"):
            return
        expected = self.snapshot["run"], self.snapshot["pendingID"]

        def present(pending):
            if target != (self.project, self.task, self.generation):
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
            ):
                self.refresh()
                return
            dialog, col = self.modal(
                tr("Question", "回答问题") if q else tr("Review change", "审批变更"), height=400 if q else 600
            )
            scope = self.project_name(project) if project else tr("No project", "无项目")
            col.append(label(scope + " · " + pending["title"], "small", True))
            if project:
                col.append(label(project["folder"], "small", True))
            choice = box(spacing=12)

            def watch():
                if self.closed or not dialog.get_visible():
                    return False

                def checked(current):
                    if dialog.get_visible() and (
                        not current or current.get("card") != card or current["run"] != pending["run"]
                        or current["project"] != self.project or target != (self.project, self.task, self.generation)
                    ):
                        dialog.close()

                self.async_call(
                    lambda: self.call(action="pending", task=pending["task"], project=pending["project"]), checked
                )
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

                    note = gtk.Entry(placeholder_text=tr("Note (optional)", "备注（可选）"))
                    if item.get("allowNote"):
                        col.append(note)

                    def answer():
                        return dict(
                            selected=[o["title"] for b, o in zip(buttons, item["options"]) if b.get_active()],
                            note=note.get_text().strip(),
                        )
                else:
                    field = gtk.Entry(placeholder_text=tr("Answer without secrets", "请输入回答，不要填写凭据"))
                    field.connect("changed", lambda *_: submit.set_sensitive(bool(field.get_text().strip())))
                    col.append(field)
                    answer = field.get_text
                choice.append(submit)
            else:
                approval = card["pendingApproval"]
                args["call"] = approval["callID"]
                col.append(label(approval["workspaceName"] + " / " + approval["path"], "title", True))
                col.append(
                    label(
                        tr("Create file", "新建文件")
                        if approval["toolName"] == "files.create"
                        else approval["reason"],
                        wrap=True,
                    )
                )
                for key, heading in (
                    ("previousText", tr("Original", "原文")),
                    ("text", tr("New content", "新内容")),
                ):
                    if key in approval:
                        col.append(label(heading, "section"))
                        col.append(label(approval[key], "card", True, selectable=True))
                choice.append(button(tr("Deny", "拒绝"), lambda: dispatch(None, "deny")))
                if approval.get("canAllow"):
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

        def read():
            pending = self.call(action="pending", task=target[1], project=target[0])
            return pending, self.call(action="desktop") if still_pending else None

        def finish(result):
            pending, state = result or (None, None)
            if not still_pending or still_pending(state):
                present(pending)

        self.async_call(read, finish)


if __name__ == "__main__":
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    sys.exit(main())
