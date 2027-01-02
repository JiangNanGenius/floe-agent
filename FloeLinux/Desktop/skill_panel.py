# SPDX-License-Identifier: MPL-2.0
"""User-installed text skills and verified, platform-labelled catalog previews."""

from pathlib import Path
import local_skills


def filter_items(items, text):
    words = text.casefold().split()
    return [item for item in items if all(
        word in (" ".join((item["id"], item.get("title", ""), item["description"]))).casefold() for word in words
    )]


def included(tr):
    for name, title, summary, guide in (
        ("project-inventory", tr("Project inventory", "项目盘点"),
         tr("Map the project and identify missing documentation.", "梳理项目结构和缺失的说明。"),
         tr("List top-level files first. Read the README and relevant text manifests only. Group evidence by purpose, cite relative paths, and mark anything unverified. Never open credentials. Return a short inventory and prioritized next checks.",
            "先列出顶层文件，只读项目说明和相关文字清单。按用途分组，引用相对路径，标出未核实项。跳过凭据。输出简短清单和按优先级排列的待查事项。")),
        ("document-review", tr("Document review", "文档审校"),
         tr("Review a text document against the requested changes.", "对照需求审校文档并列出修改建议。"),
         tr("Read the named document. Compare it with the user's stated requirements. For each issue quote a short passage and suggest an exact replacement. Separate factual gaps from wording. If asked to edit, read again before proposing the approved revision and verify the result.",
            "读取指定文档，逐项对照用户的要求。每个问题引用一小段原文并给出可替换的文字。区分事实缺口与措辞问题。如需修改，先重读原文，再提交修改并核实结果。")),
        ("release-checklist", tr("Release checklist", "发布核对"),
         tr("Check release notes and version evidence.", "核对发行说明和版本证据。"),
         tr("Read the relevant release notes and version files. Compare version, date, supported platforms and migration steps. Flag mismatches with paths. Separate builds, tests, publication and live checks. Never publish or claim unverified results.",
            "读取相关发行说明和版本文件。核对版本、日期、平台和迁移步骤。标出不一致项及路径。分别列出构建、测试、发布和线上验证情况。不要执行发布或声称未验证的结果。")),
    ):
        source = f"---\nname: {name}\ndescription: {summary}\n---\n{guide}\n"
        yield dict(local_skills.parse(source), source=source, title=title)


class Skills:
    def __init__(self, window, ui, flow, panel, *, previews=()):
        self.window, self.ui, self.flow = window, ui, flow
        self.panel = panel
        # Supplied only by a caller with a verified read-only projection. No URL/file loader.
        self.previews = tuple(previews)
        self.return_id = self.return_offset = None
        self.viewport = panel.get_parent()
        self.restore = ui.history_panel.ScrollRestore(ui, self.viewport)
        self.restore.on_input = self.forget_row
        flow.page_escape[4] = self.escape
        self.items = []
        self.token = None
        self.chooser = None
        self.loading = self.saving = False
        tr, gtk = ui.tr, ui.gtk
        row = ui.box(spacing=6)
        self.query = gtk.SearchEntry(hexpand=True, placeholder_text=tr("Search skills", "搜索技能"))
        self.query.update_property([gtk.AccessibleProperty.LABEL], [tr("Search skills", "搜索技能")])
        self.query.connect("changed", self.render)
        self.query.connect("activate", self.first)
        self.query.connect("stop-search", lambda *_: self.query.set_text(""))
        row.append(self.query)
        self.add = ui.button(tr("Import SKILL.md", "导入 SKILL.md"), self.pick, "document-open")
        row.append(self.add)
        self.refresh = ui.button(tr("Refresh Hub", "刷新目录"), self.refresh_hub, "view-refresh")
        row.append(self.refresh)
        self.included = tuple(included(tr))
        self.hub_status = ui.label("", "small", True)
        panel.append(self.hub_status)
        panel.append(row)
        self.status = ui.label("", "small", True)
        panel.append(self.status)
        self.list = ui.box(True, 6)
        panel.append(self.list)
        panel.connect("map", self.load)
        # Opening Settings directly on Skills can map the stack before this controller exists.
        if panel.get_mapped():
            self.load()
        panel.connect("unmap", lambda *_: self.invalidate())
        flow.dialog.connect("unrealize", lambda *_: self.invalidate())

    def escape(self):
        if self.active() and self.query.get_text():
            self.query.set_text("")
            self.query.grab_focus()
            return True
        # An empty SearchEntry would otherwise consume Escape before the dialog.
        focus = self.flow.dialog.get_focus()
        if (self.active() and self.flow.route.rail and not self.flow.entry.get_text() and focus
                and (focus == self.query or focus.is_ancestor(self.query))):
            self.flow.dialog.close()
            return True
        return False

    def forget_row(self):
        self.return_id = self.return_offset = None

    def remember_row(self, key):
        self.return_id, self.return_offset = key, None
        row = self.actions.get(key)
        if row and self.flow.dialog.get_focus() == row:
            point = row.translate_coordinates(self.panel, 0, 0)
            if point:
                self.return_offset = self.viewport.get_vadjustment().get_value() - point[1]

    def invalidate(self):
        self.token = None
        if not self.flow.details:
            self.forget_row()
        if self.chooser:
            picker, self.chooser = self.chooser, None
            picker.destroy()

    def active(self):
        return self.panel.get_mapped() and not self.flow.details and not self.saving

    def load(self, *_):
        if not self.active():
            return
        token = self.token = object()
        self.loading = True
        self.add.set_sensitive(False)
        self.status.set_text(self.ui.tr("Loading…", "正在读取…"))
        self.list.set_sensitive(False)

        interrupted = object()

        def read():
            try:
                return self.window.call(action="skills", mode="list")
            except (ConnectionError, TimeoutError):
                return interrupted

        def finish(result):
            if token is not self.token or not self.active():
                return
            self.loading = False
            self.list.set_sensitive(True)
            if result is None or (self.window.state or {}).get("localSkills") is not True:
                self.forget_row()
                self.items = []
            elif result is not interrupted:
                self.items = result["skills"]
                self.add.set_sensitive(True)
                self.refresh.set_sensitive(True)
                self.set_catalog(result)
            self.render()
            key, offset = self.return_id, self.return_offset
            self.forget_row()
            target = self.actions.get(key, self.add)
            if key and self.flow.dialog.get_focus() is None and target.get_mapped():
                target.grab_focus()
                if offset is not None and target is not self.add:
                    def current():
                        return (token is self.token and self.active() and self.actions.get(key) is target
                                and self.flow.dialog.get_focus() == target)

                    def position():
                        point = target.translate_coordinates(self.panel, 0, 0)
                        return point[1] + offset if point else self.viewport.get_vadjustment().get_value()

                    self.restore.schedule(self.viewport, current, position)

        self.window.async_call(read, finish)

    def set_catalog(self, result):
        tr = self.ui.tr
        if "previews" in result:
            self.previews = tuple(dict(r, title=tr(*r["title"]), description=tr(*r["description"]))
                                  for r in result["previews"])
        self.hub_status.set_text(
            tr("Catalog verification failed.", "目录验证失败。") if result.get("catalogError") else
            tr("Verified catalog · ", "已验签目录 · ") + str(len(self.previews)) if self.previews else
            tr("Refresh to browse the official catalog.", "刷新即可浏览官方目录。"))

    def refresh_hub(self):
        if not self.active() or self.loading or not self.add.get_sensitive():
            return
        token = self.token = object()
        self.refresh.set_sensitive(False)
        self.hub_status.set_text(self.ui.tr("Checking catalog…", "正在核验目录…"))
        def done(data):
            if self.token is not token or not self.active():
                return
            self.refresh.set_sensitive(True)
            if data:
                self.set_catalog(data)
                self.render()
            else:
                self.hub_status.set_text(self.ui.tr("Refresh failed. Catalog unchanged.", "刷新失败，已保留原目录。"))
        self.window.async_call(lambda: self.window.call(action="skills", mode="refresh"), done)

    def first(self, *_):
        if self.loading or not self.add.get_sensitive():
            return
        first = self.list.get_first_child()
        if isinstance(first, self.ui.gtk.Button) and first.get_mapped():
            first.emit("clicked")

    def render(self, query=None):
        if query is not None:
            self.forget_row()
        if self.loading:
            return
        ui, tr = self.ui, self.ui.tr
        ui.clear(self.list)
        self.actions = {}
        found = filter_items(self.items, self.query.get_text())
        if not self.add.get_sensitive():
            self.show_retry(found)
            return
        self.status.set_text(
            tr("Local skills", "本地技能") if found else
            tr("No matching skills", "没有匹配的技能") if self.query.get_text().strip() else
            tr("Import a local SKILL.md to get started.", "可从本机导入 SKILL.md。")
        )
        for item in found:
            action = ui.button(item["id"], lambda r=item: self.open(r), "go-next")
            action.get_child().append(ui.label(
                tr("Enabled", "已启用") if item["enabled"] else tr("Disabled", "已停用"), "small"
            ))
            self.actions[item["id"]] = action
            self.list.append(action)
            self.list.append(ui.label(item["description"], "small", True))

        have = {r["id"] for r in self.items}
        for item in filter_items(self.included, self.query.get_text()):
            if item["id"] in have:
                continue
            self.status.set_text(tr("Skills", "技能"))
            action = ui.button("Linux · " + item["title"],
                               lambda r=item: self.open(dict(r, revision=None), importing=True), "go-next")
            self.actions[item["id"]] = action
            self.list.append(action)
            self.list.append(ui.label(item["description"], "small", True))
        for item in filter_items(self.previews, self.query.get_text()):
            self.status.set_text(tr("Skills", "技能"))
            action = ui.button(item["title"] + " · " + item["source"].split(" · ")[-1], lambda r=item: self.discover(r), "go-next")
            self.actions[item["id"]] = action
            self.list.append(action)
            self.list.append(ui.label(item["description"], "small", True))

    def show_retry(self, found):
        ui, tr = self.ui, self.ui.tr
        self.status.set_text(tr("Refresh failed. Showing the previous list.", "刷新失败，显示上次读取的列表。")
                             if self.items else tr("Could not load skills.", "未能读取技能。"))
        key = self.return_id if any(item["id"] == self.return_id for item in found) else None
        token = self.token

        def retry():
            if (token is not self.token or not self.active() or self.loading
                    or button.get_parent() is not self.list):
                return
            if key:
                self.remember_row(key)
            if self.flow.dialog.get_focus() == button:
                self.flow.dialog.set_focus(None)
            self.load()

        # Keep Retry reachable at the previous row even far below the search field.
        button = ui.button(tr("Refresh failed · Retry", "刷新失败 · 重试"), retry, "view-refresh")
        if not key:
            self.list.append(button)
        for item in found:
            if item["id"] == key:
                self.actions[key] = button
                self.list.append(button)
            row = ui.button(item["id"], None)
            row.set_sensitive(False)
            self.list.append(row)
            self.list.append(ui.label(item["description"], "small", True))

    def discover(self, row):
        if not self.active() or self.loading or not self.add.get_sensitive() or row not in self.previews:
            return
        self.remember_row(row["id"])
        _, page = self.flow.push(row["title"])
        for text in (row["description"], row["version"], row["source"],
                     self.ui.tr("Preview only. No Linux package.", "仅可预览，暂无 Linux 安装包。")):
            page.append(self.ui.label(text, wrap=True))

    def pick(self):
        if self.chooser or not self.active() or not self.add.get_sensitive():
            return
        self.token = None
        self.refresh.set_sensitive(True)
        gtk, tr = self.ui.gtk, self.ui.tr
        chooser = self.chooser = gtk.FileChooserNative.new(
            tr("Choose SKILL.md", "选择 SKILL.md"), self.flow.dialog, gtk.FileChooserAction.OPEN,
            tr("Preview", "预览"), tr("Cancel", "取消")
        )
        chooser.set_modal(True)
        pattern = gtk.FileFilter()
        pattern.set_name("SKILL.md")
        pattern.add_pattern("SKILL.md")
        chooser.add_filter(pattern)

        def chosen(picker, result):
            if picker is not self.chooser:
                return
            file = picker.get_file() if result == gtk.ResponseType.ACCEPT else None
            self.chooser = None
            picker.destroy()
            if self.active() and file is not None:
                self.preview(file.get_path() if file.is_native() else None)

        chooser.connect("response", chosen)
        chooser.show()

    def preview(self, path):
        if not self.active():
            return
        tr = self.ui.tr
        token = self.token = object()
        self.status.set_text(tr("Reading…", "正在读取…"))

        def finish(item):
            if not self.active() or token is not self.token:
                return
            if not item:
                self.status.set_text(tr("Choose a valid UTF-8 SKILL.md up to 32 KiB.",
                                        "请选择有效的 UTF-8 格式 SKILL.md，最大 32 KiB。"))
                return
            old = next((r for r in self.items if r["id"] == item["id"]), None)
            self.open(dict(item, revision=old["revision"] if old else None), importing=True)

        self.window.async_call(lambda: local_skills.read_file(Path(path)) if path else None, finish)

    def open(self, row, importing=False):
        if (not self.active() or self.loading or not self.add.get_sensitive()
                or (not importing and row not in self.items)):
            return
        ui, tr = self.ui, self.ui.tr
        self.remember_row(row["id"])
        detail, page = self.flow.push(row["id"], busy=lambda: self.saving)
        hint = ui.label(tr("Reading…", "正在读取…"), "small", True)
        page.append(hint)
        actions = ui.box(spacing=8)
        page.append(actions)
        key = dict(id=row["id"], revision=row["revision"])

        def change(mode, **values):
            if self.saving or not detail.current():
                return
            self.saving = True
            detail.step_back = None
            actions.set_sensitive(False)
            hint.set_text(tr("Saving…", "正在保存…"))

            def finish(result):
                self.saving = False
                if not detail.current():
                    return
                if result is not None:
                    self.items = result["skills"]
                    detail.close()
                else:
                    hint.set_text(tr("Not saved. Go back and check the current version or limits.",
                                     "未保存。请返回核对最新版本或数量上限。"))

            self.window.async_call(lambda: self.window.call(action="skills", mode=mode, **key, **values), finish)

        def action(title, callback, *args, **kwargs):
            button = ui.button(title, None, *args, **kwargs)

            def invoke(source):
                # A delayed activation must still belong to the displayed step.
                if source.get_parent() is actions and detail.current() and not self.saving:
                    callback()

            button.connect("clicked", invoke)
            actions.append(button)
            return button

        def confirm():
            ui.clear(actions)
            detail.step_back = cancel
            hint.set_text(tr("Remove this skill? The original file stays in place.",
                             "移除此技能？原文件会保留。"))
            keep = action(tr("Cancel", "取消"), cancel)
            action(tr("Remove", "移除"), lambda: change("remove"), "edit-delete")
            keep.grab_focus()

        def cancel():
            controls(returning=True)
            return True

        def controls(returning=False):
            detail.step_back = None
            ui.clear(actions)
            if importing:
                hint.set_text(tr("Save a disabled copy. Only the text is imported.", "仅保存文字副本，初始为停用。"))
                name = tr("Replace", "替换") if row["revision"] else tr("Import", "导入")
                action(name, lambda: change("import", source=row["source"]), style="primary")
            else:
                hint.set_text(tr("When enabled, new local Agent tasks can send this text to the model on request.",
                                 "启用后，新建本机智能体任务可按需将这份文字发给模型。"))
                name = tr("Disable", "停用") if row["enabled"] else tr("Enable", "启用")
                action(name, lambda: change("enable", enabled=not row["enabled"]), style="primary")
                remove = action(tr("Remove", "移除"), confirm, "edit-delete")
                if returning:
                    remove.grab_focus()

        def show(result):
            if not detail.current():
                return
            if not result or result["digest"] != row["digest"] or result["id"] != row["id"]:
                hint.set_text(tr("Skill changed. Go back and reopen it.", "技能已变化，请返回重新打开。"))
                return
            page.append(ui.label(result["source"], wrap=True, selectable=True))
            controls()

        if importing:
            show(row)
        else:
            self.window.async_call(lambda: self.window.call(action="skills", mode="detail", **key), show)
