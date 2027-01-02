# SPDX-License-Identifier: MPL-2.0
"""Local settings navigation. Search terms are static, never taken from widgets."""

import unicodedata

# key, page, English title, Chinese title, aliases. No paths, projects or configured values.
ITEMS = (
    ("skills", 4, "Skills", "技能", "Skill Hub SKILL.md 技能库 技能中心 本地技能"),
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
    ("verification", 0, "Full Access verification", "完全访问验证", "approval fingerprint password 权限 审批 二级密码 指纹"),
    ("publicweb", 0, "Public web", "公开网页", "联网搜索 SearXNG web search"),
    ("web", 0, "WebUI", "WebUI", "web ui browser local browser 本机浏览器 网页 连接"),
    ("sharing", 0, "Shared projects", "共享项目", "WebUI projects files 网页项目 项目授权 文件权限"),
    ("options", 0, "WebUI options", "WebUI 选项", ""),
    ("models", 1, "Model providers", "模型供应商", "模型配置 服务商 模型设置 models services"),
    ("catalog", 1, "Provider catalog", "供应商目录", "模型列表 服务商目录 model list presets"),
    ("protocol", 1, "API type", "接口类型", "协议 protocol chat completions responses anthropic"),
    ("endpoint", 1, "Endpoint", "服务地址", "接口地址 模型地址 api base url"),
    ("model", 1, "Model ID", "模型 ID", "模型ID 模型名称 模型名 model name"),
    ("auth", 1, "Use an API key", "使用 API 密钥", "临时密钥 系统密钥环 keyring 秘钥 认证 authentication api key credentials"),
    ("devices", 2, "Devices", "设备", ""),
    (
        "link",
        2,
        "Device Link · Beta",
        "设备互联 · Beta",
        "设备同步 设备联动 跨设备 配对 远程执行 sync paired devices pairing remote executor",
    ),
    ("projects", 2, "Workbench projects", "工作台项目", "添加项目 工作区 文件夹 add project workspace folder"),
    ("updates", 3, "Check for updates", "检查更新", "版本 version upgrade"),
    ("storage", 3, "Data & storage", "数据与存储", "data storage 空间 用量 usage disk"),
    ("location", 3, "Work and data folder", "工作与数据目录", "迁移 存储位置 默认目录 move storage location"),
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


class Route:
    """The allocated settings panel determines navigation, independently of the workspace."""

    def __init__(self, initial, width):
        self.index = initial if initial is not None else 0
        self.compact = width < 740
        self.detail = initial is not None or not self.compact

    @property
    def rail(self):
        return not self.compact or not self.detail

    def open(self, index):
        self.index = index
        self.detail = True

    def back(self):
        if self.compact:
            self.detail = False

    def resize(self, width):
        if width <= 0 or self.compact == (width < 740):
            return False
        self.compact = width < 740
        self.detail = True
        return True


class Search:
    def __init__(self, ui, dialog, rail, panels, route, navigate, categories_page):
        self.ui, self.dialog = ui, dialog
        self.panels, self.route = panels, route
        self.navigate, self.categories_page = navigate, categories_page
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
        # SearchEntry consumes Escape even when empty. Popovers, detail pages
        # and nonempty searches have already handled their Escape in key().
        self.entry.connect("stop-search", lambda *_: self.dialog.close())
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        dialog.add_controller(keys)

    def attach(self, stack, back):
        self.stack, self.back = stack, back
        self.details = []
        self.page_escape = {}
        self.dialog.settings_flow = self
        self.dialog.connect("close-request", lambda *_: any(d.busy() for d in self.details))
        self.dialog.connect("unrealize", self.dispose)

    def dispose(self, *_):
        while self.details:
            self.details.pop().cancel()
        self.dialog.settings_flow = None

    def push(self, title, panel=None, *, cancel=lambda: None, busy=lambda: False):
        ui = self.ui
        self.unmark()
        detail = Detail(self, self.dialog.get_focus(), cancel, busy)
        self.details.append(detail)
        self.dialog.set_focus(None)
        self.back.set_visible(False)
        row = ui.box(spacing=8)
        button = ui.button(ui.tr("Back", "返回"), detail.back, "go-previous", only=True)
        row.append(button)
        row.append(ui.label(title, "title", hexpand=True))
        detail.page.append(ui.margins(row, 10))
        if panel is None:
            panel = ui.margins(ui.box(True, 14), 18)
            detail.page.append(ui.scroll(panel))
        else:
            detail.page.append(panel)
        self.stack.add_child(detail.page)
        self.stack.set_visible_child(detail.page)
        button.grab_focus()
        return detail, panel

    def pop(self):
        if not self.details or self.details[-1].busy():
            return False
        detail = self.details.pop()
        detail.cancel()
        self.dialog.set_focus(None)
        if self.details:
            self.stack.set_visible_child(self.details[-1].page)
        else:
            self.stack.set_visible_child_name(str(self.route.index))
            self.back.set_visible(self.route.compact)
        self.stack.remove(detail.page)
        if detail.origin and detail.origin.get_mapped():
            detail.origin.grab_focus()
        return True

    def leave_details(self, index):
        if (index != self.route.index and not self.can_leave()) or any(d.busy() for d in self.details):
            return False
        while self.details:
            self.pop()
        return True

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
        if not self.navigate(page):
            return
        self.entry.set_text("")
        if self.route.rail:
            self.entry.grab_focus()
        target = self.marked = self.targets[name]
        target.add_css_class("settings-hit")
        panel = self.panels[page]
        frames = 0

        def reveal(*_):
            nonlocal frames
            frames += 1
            if self.marked is not target or not self.route.detail or self.route.index != page:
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

    def popover(self, widget):
        if isinstance(widget, self.ui.gtk.Popover) and widget.get_mapped():
            return widget
        child = widget.get_first_child()
        while child is not None:
            popup = child.get_mapped() and self.popover(child)
            if popup:
                return popup
            child = child.get_next_sibling()
        return False

    def key(self, _event, key, _code, mods):
        gdk = self.ui.gdk
        # A drop-down owns the first Escape. Do not also pop its page.
        if key == gdk.KEY_Escape:
            popup = self.popover(self.dialog)
            if popup:
                popup.popdown()
                return True
            handle = self.page_escape.get(self.route.index)
            if self.route.detail and not self.details and handle and handle():
                return True
        if self.details and key == gdk.KEY_Escape and not (self.in_entry() and self.entry.get_text()):
            self.details[-1].back()
            return True
        if key == gdk.KEY_f and mods & gdk.ModifierType.CONTROL_MASK:
            if not self.leave_details(self.route.index):
                return True
            if not self.categories_page():
                return True
            self.entry.grab_focus()
            self.entry.select_region(0, -1)
            return True
        if not self.route.rail:
            if key == gdk.KEY_Escape:
                self.categories_page()
                return True
            return False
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


class Detail:
    """One inline settings level. Late completions cannot close a newer page."""

    def __init__(self, flow, origin, cancel, busy):
        self.flow, self.origin = flow, origin
        self.cancel, self.busy = cancel, busy
        self.page = flow.ui.box(True, 4, vexpand=True)
        self.step_back = None

    def current(self):
        f = self.flow
        return bool(f.dialog.get_visible() and f.details and f.details[-1] is self)

    def close(self):
        if self.current():
            self.flow.pop()

    def back(self):
        if self.current() and not (self.step_back and self.step_back()):
            self.close()
