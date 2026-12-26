# SPDX-License-Identifier: MPL-2.0
"""Local GTK theme settings and explicit, cancellable imports."""

from threading import Event

import desktop_preferences as prefs
import holiday_effects as effects
import theme_catalog as catalog
import theme_pack
import theme_scene
import theme_ambient as ambient


def swatch(ui, theme):
    colors = theme.palette[2:4]
    path = '<svg xmlns="http://www.w3.org/2000/svg" width="36" height="36">'
    for x, color in zip((13, 23), colors):
        path += f'<circle cx="{x}" cy="18" r="11" fill="#{color}"/>'
    icon = theme_scene.pixbuf((path + "</svg>").encode(), "svg")
    return ui.gtk.Image.new_from_paintable(ui.gdk.Texture.new_for_pixbuf(icon))


def mount(window, ui, dialog, general, add, controls, commit):
    h, tr, gtk = window.holidays, ui.tr, ui.gtk
    title = tr("Theme", "主题")
    def manage():
        if button.get_mapped() and not dialog.settings_flow.details:
            Manager(window, ui, dialog)

    button = ui.button(title, manage)
    add(title, button, general)
    controls["style"] = button
    toggle = gtk.Switch(active=h.automatic, valign=gtk.Align.CENTER)
    add(tr("Automatic holiday themes", "节日自动切换"), toggle, general)
    controls["holiday"] = toggle

    def change(widget, *_):
        value = widget.get_active()
        if value != h.automatic:
            commit("holiday", value, lambda: widget.set_active(not value))

    def reflect():
        row = ui.box(spacing=4)
        row.append(swatch(ui, h.current))
        name = ui.label(h.current.label(ui))
        name.set_max_width_chars(18)
        row.append(name)
        row.append(gtk.Image.new_from_icon_name("go-next-symbolic"))
        button.set_child(row)
        toggle.set_active(h.automatic)

    reflect()
    toggle.connect("notify::active", change)
    h.listeners.add(reflect)
    dialog.connect("unrealize", lambda *_: h.listeners.discard(reflect))


class Manager:
    def __init__(self, window, ui, parent):
        self.w, self.ui, self.tr, self.gtk = window, ui, ui.tr, ui.gtk
        self.cancel = Event()
        self.saving = False
        self.dialog = parent
        self.detail, self.page = parent.settings_flow.push(
            self.tr("Theme", "主题"), cancel=self.closed, busy=lambda: self.saving
        )
        window.holidays.listeners.add(self.status)
        self.show()

    def closed(self, *_):
        self.cancel.set()
        self.w.holidays.listeners.discard(self.status)

    def status(self):
        active = self.w.holidays.current
        if hasattr(self, "heading"):
            self.heading.set_text(self.tr("Showing ", "当前显示 · ") + active.label(self.ui))
            self.heading.set_visible(active.seasonal)

    def message(self, value):
        self.page.append(self.ui.label(value, "small", wrap=True))

    def show(self):
        ui, tr = self.ui, self.tr
        ui.clear(self.page)
        try:
            self.state, _ = prefs.themes(self.w.root)
        except prefs._ERRORS:
            self.message(tr("Theme settings unavailable.", "主题设置不可用。"))
            return
        h = self.w.holidays
        self.heading = ui.label("", "small", wrap=True)
        self.page.append(self.heading)
        self.status()
        selector = ui.box(spacing=8)
        caption = tr("Ambient effects", "氛围特效")
        selector.append(ui.label(caption, hexpand=True))
        names = list(ambient.NAMES)
        choice = self.gtk.DropDown.new_from_strings([tr(*pair) for pair in ambient.NAMES.values()])
        choice.update_property([self.gtk.AccessibleProperty.LABEL], [caption])
        choice.set_selected(names.index(self.state["ambient"]))
        def pick(widget, *_):
            index = widget.get_selected()
            if index < len(names):
                self.ambient(names[index])

        choice.connect("notify::selected", pick)
        selector.append(choice)
        self.page.append(selector)
        self.page.append(ui.label(tr("Everyday theme", "日常主题"), "title"))
        state = self.state

        def select(theme, remove=False):
            # A new import can reuse a key from a row that no longer exists.
            if self.detail.current() and self.state is state and not self.saving:
                if remove:
                    self.confirm_remove(theme, state)
                else:
                    self.apply(theme)

        for key, theme in catalog.inventory(state["packages"]).items():
            selected = theme.key == h.daily.key
            row = ui.box(spacing=6)
            button = ui.button(theme.label(ui), lambda item=theme: select(item))
            button.set_hexpand(True)
            line = button.get_child()
            line.prepend(swatch(ui, theme))
            try:
                scene = theme_scene.widget_class()()
                scene.configure(theme, theme_scene.images(ui.gdk, theme))
                line.append(scene)
            except (ValueError, OSError, ui.glib.Error):
                button.set_sensitive(False)
            if selected:
                button.add_css_class("selected")
                line.append(self.gtk.Image.new_from_icon_name("object-select-symbolic"))
            row.append(button)
            if key.startswith("user:"):
                row.append(ui.button(tr("Remove", "移除"), lambda item=theme: select(item, remove=True),
                                     "user-trash", only=True))
            self.page.append(row)
        self.page.append(self.gtk.Separator())
        self.page.append(ui.button(tr("Import Theme Package", "导入主题包"), lambda: self.choose(False), "document-open"))
        self.page.append(ui.button(tr("Import from GitHub", "从 GitHub 导入"), lambda: self.choose(True), "folder-remote"))

    def confirm_remove(self, theme, state):
        ui, tr = self.ui, self.tr
        detail, page = self.dialog.settings_flow.push(tr("Remove theme?", "移除主题？"))
        page.append(ui.label(theme.label(ui), "title", wrap=True))
        page.append(ui.label(tr("The original file will stay in place.", "原文件会保留。"), wrap=True))

        def confirm():
            if not detail.current():
                return
            detail.close()
            if self.detail.current() and self.state is state:
                self.apply(theme, remove=True)

        actions = ui.box(spacing=8)
        cancel = ui.button(tr("Cancel", "取消"), detail.close)
        actions.append(cancel)
        actions.append(ui.button(tr("Remove", "移除"), confirm, "user-trash"))
        page.append(actions)
        cancel.grab_focus()

    def ambient(self, key):
        before = self.state["ambient"]

        def change(state):
            if state["ambient"] != before:
                raise ValueError("conflict")
            state["ambient"] = key

        self.save(lambda: prefs.themes(self.w.root, update=change)[0])

    def apply(self, theme, raw=None, remove=False):
        day = effects.local_now().strftime("%Y%m%d")
        state = self.state
        self.save(lambda: catalog.change(self.w.root, state, day, theme.key, raw=raw, remove=remove))

    def save(self, write):
        if self.saving or self.cancel.is_set():
            return
        self.saving = True
        self.page.set_sensitive(False)
        def done(result):
            self.saving = False
            if self.cancel.is_set():
                return
            self.page.set_sensitive(True)
            self.w.holidays.refresh()
            self.show()
            if not result:
                self.message(self.tr("Could not update. Check the current theme.", "未能更新，请核对当前主题。"))

        self.w.async_call(write, done)

    def choose(self, online):
        ui, tr, gtk = self.ui, self.tr, self.gtk
        name = tr("Import from GitHub", "从 GitHub 导入") if online else tr("Import Theme Package", "导入主题包")
        panel = ui.margins(ui.box(True, 10), 16)
        if online:
            field = gtk.Entry(placeholder_text="https://github.com/owner/repo", max_length=2049)
        else:
            field = gtk.FileChooserWidget(action=gtk.FileChooserAction.OPEN, vexpand=True)
            types = gtk.FileFilter()
            for ext in ("json", "floeTheme"):
                types.add_suffix(ext)
            types.set_name("Floe Theme")
            field.add_filter(types)
        panel.append(field)
        status = ui.label("", "small", wrap=True)
        panel.append(status)
        if not self.detail.current() or self.saving:
            return
        cancel = Event()
        dlg, _ = self.dialog.settings_flow.push(name, panel, cancel=cancel.set)

        def load():
            if cancel.is_set() or not submit.get_sensitive():
                return
            file = None if online else field.get_file()
            source = (field.get_text() if online else file.get_path() if file and file.is_native() else None)
            if not source:
                return
            self.dialog.set_focus(None)
            submit.set_sensitive(False)
            field.set_sensitive(False)
            status.set_text(tr("Reading…", "正在读取…"))

            def read():
                data = theme_pack.fetch(source, cancel) if online else theme_pack.local(source)
                return theme_pack.parse(data), data.decode("utf-8")

            def finish(result):
                if cancel.is_set() or self.cancel.is_set() or not dlg.current():
                    return
                if result:
                    try:
                        assets = theme_scene.images(ui.gdk, result[0])
                    except (ValueError, ui.glib.Error):
                        assets = None
                    if assets is not None:
                        dlg.close()
                        self.preview(source, *result, assets)
                        return
                status.set_text(tr("Could not read this theme. Check the source and format.", "无法读取主题，请检查来源及格式。"))
                field.set_sensitive(True)
                submit.set_sensitive(True)
                if online:
                    field.grab_focus()

            self.w.async_call(read, finish)

        submit = ui.button(tr("Preview", "预览"), load, style="primary")
        panel.append(submit)
        if online:
            field.connect("activate", lambda *_: load())

    def preview(self, source, theme, raw, assets):
        ui, tr, gtk = self.ui, self.tr, self.gtk
        dlg, col = self.dialog.settings_flow.push(tr("Theme Preview", "主题预览"))
        line = ui.box(spacing=8)
        line.append(swatch(ui, theme))
        line.append(ui.label(theme.label(ui), "title", wrap=True, hexpand=True))
        if assets[1]:
            line.append(gtk.Image(paintable=assets[1], pixel_size=36))
        col.append(line)
        if theme.author:
            col.append(ui.label(theme.author, "small", wrap=True))
        col.append(ui.label(source, "small", wrap=True))
        scene = theme_scene.widget_class()()
        scene.configure(theme, assets)
        if scene.get_visible():
            scene.set_halign(gtk.Align.CENTER)
            theme_scene.preview(scene, theme, ui, col, self.dialog)
        if theme.ambient != "none":
            col.append(ui.label(tr("Ambient effects", "氛围特效") + " · " + tr(*ambient.NAMES[theme.ambient]), "small"))
            field = ambient.field_class()(self.dialog)
            field.set_size_request(-1, 78)
            field.configure(theme, "auto" if self.state["ambient"] != "none" else "none")
            col.append(field)
        existing = theme.key in self.state["packages"]
        title = tr("Replace and Apply", "替换并应用") if existing else tr("Apply", "应用")

        def accept():
            if dlg.current() and not self.cancel.is_set():
                dlg.close()
                self.apply(theme, raw)

        col.append(ui.button(title, accept, style="primary"))
