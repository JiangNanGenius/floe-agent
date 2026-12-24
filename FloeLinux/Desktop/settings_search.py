# SPDX-License-Identifier: MPL-2.0
"""Local settings navigation. Search terms are static, never taken from widgets."""

import unicodedata

# key, page, English title, Chinese title, aliases. No paths, projects or configured values.
ITEMS = (
    ("general", 0, "General", "通用", "preferences 常规"),
    (
        "theme",
        0,
        "Dark appearance",
        "深色外观",
        "dark mode light theme colour color 亮色 浅色 深色模式 主题 夜间",
    ),
    ("style", 0, "Theme", "主题", "配色 外观 主题包 导入 GitHub import appearance 氛围特效 飘雪 ambient effects snow"),
    ("holiday", 0, "Automatic holiday themes", "节日自动切换", "动画 节日彩蛋 节庆 animation"),
    ("language", 0, "Language on restart", "语言（重启生效）", "中文 英文 英语 Chinese English locale"),
    ("mode", 0, "New task mode", "新任务默认模式", "默认模式 计划 聊天 智能体 agent chat plan default mode"),
    ("web", 0, "WebUI", "WebUI", "web ui browser local browser 本机浏览器 网页 连接"),
    ("sharing", 0, "Shared projects", "共享项目", "WebUI projects files 网页项目 项目授权 文件权限"),
    ("options", 0, "WebUI options", "WebUI 选项", ""),
    ("models", 1, "Model providers", "模型供应商", "模型配置 服务商 模型设置 models services"),
    ("catalog", 1, "Provider catalog", "供应商目录", "模型列表 服务商目录 model list presets"),
    ("protocol", 1, "API type", "接口类型", "协议 protocol chat completions responses anthropic"),
    ("endpoint", 1, "Endpoint", "服务地址", "接口地址 模型地址 api base url"),
    ("model", 1, "Model ID", "模型 ID", "模型ID 模型名称 模型名 model name"),
    ("auth", 1, "Use a temporary API key", "使用临时密钥", "秘钥 认证 authentication api key credentials"),
    ("devices", 2, "Devices", "设备", ""),
    (
        "link",
        2,
        "Device Link · Beta",
        "设备互联 · Beta",
        "设备同步 设备联动 跨设备 配对 远程执行 sync paired devices pairing remote executor",
    ),
    ("projects", 2, "Workbench projects", "工作台项目", "添加项目 工作区 文件夹 add project workspace folder"),
    ("storage", 3, "Data & storage", "数据与存储", "data storage 空间 用量 usage disk"),
    ("database", 3, "Local database", "本机数据库", "数据库 本地数据 database"),
    ("creative", 3, "Canvases", "画布", "创意 canvas creative"),
    ("preferences", 3, "Preferences", "偏好设置", ""),
    ("archive", 3, "Archived tasks", "已归档任务", "任务归档 历史 history archive restore 恢复"),
)


def normalize(value):
    return unicodedata.normalize("NFKC", value).casefold().replace("·", " ").replace("&", " ")


def matches(query, allowed):
    terms = normalize(query[:128]).split()
    if not terms:
        return []
    return [
        key
        for key, _, en, zh, aliases in ITEMS
        if key in allowed and all(term in normalize(" ".join((en, zh, aliases))) for term in terms)
    ]


class Search:
    def __init__(self, ui, dialog, rail, main, panels, selector):
        self.ui, self.dialog, self.rail, self.main = ui, dialog, rail, main
        self.panels, self.selector = panels, selector
        self.targets = dict(zip(("general", "models", "devices", "storage"), panels))
        self.buttons = []
        self.marked = None
        self.can_leave = lambda: True
        gtk, tr = ui.gtk, ui.tr
        self.panel = ui.box(True, 5, margin_top=12)
        rail.prepend(self.panel)
        self.entry = gtk.SearchEntry(placeholder_text=tr("Search settings", "搜索设置"))
        self.entry.set_property("max-width-chars", 17)
        self.entry.update_property([gtk.AccessibleProperty.LABEL], [tr("Search settings", "搜索设置")])
        self.panel.append(self.entry)
        self.list = ui.box(True, 2)
        self.results = ui.scroll(self.list)
        self.results.set_vexpand(False)
        self.results.set_propagate_natural_height(True)
        self.results.set_max_content_height(164)
        self.results.set_visible(False)
        self.panel.append(self.results)
        self.entry.connect("changed", self.update)
        self.entry.connect("activate", lambda *_: self.first())
        self.entry.connect("stop-search", lambda *_: self.entry.set_text(""))
        selector.connect("notify::selected", lambda *_: self.unmark())
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        dialog.add_controller(keys)

    def resize(self, compact):
        target = self.main if compact else self.rail
        previous = self.panel.get_parent()
        if previous is target:
            return
        focused = self.in_entry()
        previous.remove(self.panel)
        target.prepend(self.panel)
        self.panel.set_margin_start(12 if compact else 0)
        self.panel.set_margin_end(12 if compact else 0)
        if focused:
            self.entry.grab_focus()

    def in_entry(self):
        focus = self.dialog.get_focus()
        return focus is not None and (focus == self.entry or focus.is_ancestor(self.entry))

    def bind(self, **targets):
        for name, widget in targets.items():
            self.targets[name] = widget
            widget.connect("notify::sensitive", self.update)
            widget.connect("notify::visible", self.update)
        self.update()

    def available(self):
        return {name for name, target in self.targets.items() if target.get_visible() and target.is_sensitive()}

    def unmark(self):
        if self.marked:
            self.marked.remove_css_class("settings-hit")
            self.marked = None

    def update(self, *_):
        query = self.entry.get_text()
        if not query.strip() and not self.results.get_visible():
            return
        self.unmark()
        self.ui.clear(self.list)
        self.buttons = []
        self.results.set_visible(bool(query.strip()))
        if not query.strip():
            return
        hits = matches(query, self.available())
        if not hits:
            self.list.append(self.ui.label(self.ui.tr("No matching settings", "没有匹配的设置"), "small", True))
        button_map = {}
        for name, page, en, zh, _ in ITEMS:
            if name not in hits:
                continue
            button = self.ui.button(self.ui.tr(en, zh), lambda k=name, p=page: self.go(k, p, button_map[k]))
            button_map[name] = button
            self.buttons.append(button)
            self.list.append(button)
        self.results.get_vadjustment().set_value(0)

    def go(self, name, page, button):
        if button not in self.buttons or not self.dialog.get_visible() or name not in self.available():
            return
        if self.selector.get_selected() != page and not self.can_leave():
            self.entry.set_text("")
            return
        self.selector.set_selected(page)
        self.entry.set_text("")
        self.entry.grab_focus()
        target = self.marked = self.targets[name]
        target.add_css_class("settings-hit")
        panel = self.panels[page]
        frames = 0

        def reveal(*_):
            nonlocal frames
            frames += 1
            if self.marked is not target or self.selector.get_selected() != page:
                return False
            if not target.get_mapped() or not target.get_height():
                return frames < 6
            viewport = panel.get_parent()
            ok, bounds = target.compute_bounds(viewport)
            if ok:
                adj = viewport.get_vadjustment()
                start = bounds.get_y()
                adj.clamp_page(
                    max(0, start - 10), start + min(bounds.get_height() + 10, max(1, adj.get_page_size() - 12))
                )
            return False

        self.dialog.add_tick_callback(reveal)

    def first(self):
        if self.buttons:
            self.buttons[0].emit("clicked")

    def key(self, _event, key, _code, mods):
        gdk = self.ui.gdk
        if key == gdk.KEY_f and mods & gdk.ModifierType.CONTROL_MASK:
            self.entry.grab_focus()
            self.entry.select_region(0, -1)
            return True
        if key == gdk.KEY_Escape and self.entry.get_text():
            self.entry.set_text("")
            self.entry.grab_focus()
            return True
        if self.buttons and key in (gdk.KEY_Down, gdk.KEY_Up):
            focus = self.dialog.get_focus()
            if focus in self.buttons or self.in_entry():
                idx = self.buttons.index(focus) if focus in self.buttons else -1
                nxt = idx + (1 if key == gdk.KEY_Down else -1)
                if 0 <= nxt < len(self.buttons):
                    self.buttons[nxt].grab_focus()
                else:
                    self.entry.grab_focus()
                return True
        return False
