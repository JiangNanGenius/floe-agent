# SPDX-License-Identifier: MPL-2.0
"""Project controls for the local owner. Browser clients never see this channel."""


def display_name(row, local):
    """Retain the desktop suffix, with the same numbered prefix shown in the browser."""
    name = row.get("webName") or row["name"]
    if local.startswith(row["name"]):
        return name + local[len(row["name"]):]
    return name + " · " + local


def change(row, field, active):
    if field not in ("shared", "webFiles") or type(active) is not bool:
        raise ValueError()
    if field == "webFiles" and not (row["shared"] and row["files"]):
        raise ValueError()
    return dict(action="web-scope", mode="set", projectID=row["id"], revision=row["revision"],
                shared=active if field == "shared" else True, files=active if field == "webFiles" else False)


class WebProjects:
    def __init__(self, window, ui, dialog):
        self.w, self.ui, self.dialog = window, ui, dialog
        self.busy = self.reading = False
        self.snapshot = None
        self.token = None
        self.conflict = False
        self.status = ui.label("", "small", True, visible=False)
        self.rows = ui.box(True, 10)
        content = ui.box(True, 8, margin_top=10)
        content.append(ui.label(ui.tr(
            "Paired browsers see shared projects and tasks started there on the web. Changes hide earlier web tasks.",
            "网页只显示共享项目和本次授权下的网页任务。修改权限会隐藏原网页任务。"), "small", True))
        content.append(self.rows)
        content.append(self.status)
        self.expander = ui.gtk.Expander(label=ui.tr("Shared projects", "共享项目"), child=content)
        self.expander.connect("notify::expanded", lambda *_: self.refresh())

    def visible(self):
        return not self.w.closed and self.dialog.get_visible() and self.expander.get_expanded()

    def refresh(self):
        if not self.visible():
            self.token = self.snapshot = None
            self.conflict = False
            self.message("")
            self.ui.clear(self.rows)
            return
        if self.busy or self.reading:
            return
        self.reading = True
        before = self.token

        def done(reply):
            self.reading = False
            if not self.busy and self.visible() and self.token is before:
                self.display(reply)

        self.w.async_call(lambda: self.w.call(action="web-scope", mode="list"), done)

    def submit(self, token, row, field, active):
        if token is not self.token or not self.visible() or self.busy:
            return
        data = change(row, field, active)
        self.busy = True
        self.rows.set_sensitive(False)
        self.token = self.snapshot = None
        self.status.set_visible(False)

        def done(reply):
            self.busy = False
            if not self.visible():
                return
            if not reply:
                self.ui.clear(self.rows)
                self.conflict = True
                self.message(self.ui.tr("Change not confirmed. Check permissions.",
                                        "未确认更改，请核对权限。"))
                self.refresh()
                return
            self.conflict = False
            self.display(reply)

        self.w.async_call(lambda: self.w.call(**data), done)

    def message(self, value):
        self.status.set_text(value)
        self.status.set_visible(bool(value))

    def display(self, reply):
        ui, tr = self.ui, self.ui.tr
        projects = reply.get("projects") if isinstance(reply, dict) else None
        local = {p["id"]: p for p in (self.w.state or {}).get("projects", [])}
        if not isinstance(projects, list):
            self.token = self.snapshot = None
            ui.clear(self.rows)
            self.message(tr("Sharing unavailable. Check the local service.", "共享设置不可用，请检查本机服务。"))
            return
        if not self.conflict:
            self.message("")
        names = {}
        for p in projects:
            item = local.get(p["id"])
            # Never guess a grant from a project name, including after revocation.
            if item and item["name"] == p["name"]:
                names[p["id"]] = self.w.project_name(item)
            else:
                names[p["id"]] = p["name"] + " · " + p["id"][:8]
        if self.snapshot == (projects, names):
            return
        self.snapshot = (projects, names)
        self.token = token = object()
        ui.clear(self.rows)
        self.rows.set_sensitive(True)
        if not projects:
            self.rows.append(ui.label(tr("No workbench projects", "暂无工作台项目"), "small"))
        for project in sorted(projects, key=lambda item: names[item["id"]].casefold()):
            name = display_name(project, names[project["id"]])
            group = ui.box(True, 4)
            self.rows.append(group)

            def option(field, title, accessible, row=project):
                line = ui.box(spacing=8, margin_start=18 if field == "webFiles" else 0)
                line.append(ui.label(title, wrap=True, hexpand=True))
                switch = ui.gtk.Switch(active=row[field], valign=ui.gtk.Align.CENTER)
                switch.set_tooltip_text(accessible)
                switch.update_property([ui.gtk.AccessibleProperty.LABEL], [accessible])
                switch.connect("notify::active", lambda widget, _:
                               self.submit(token, row, field, widget.get_active()))
                line.append(switch)
                group.append(line)

            option("shared", name, tr("Share ", "共享 ") + name)
            if project["files"] and project["shared"]:
                title = tr("File access", "文件访问")
                option("webFiles", title, name + " · " + title)
                group.append(ui.label(tr("Writes require local approval.", "写入需在本机逐次审批。"),
                                      "small", True, margin_start=18))
