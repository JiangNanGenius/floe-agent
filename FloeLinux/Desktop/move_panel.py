# SPDX-License-Identifier: MPL-2.0
"""A shared single-row move action for the sidebar and Task center."""

from store import uid


def available(w, row):
    return (
        not w.temp
        and not w.busy
        and (w.state or {}).get("moveThread") is True
        and row.get("canMove") is True
        and not row.get("archived")
        and (row["projectID"] is not None or bool(w.state["projects"]))
    )


def source(row):
    return dict(
        action="compose",
        task=row["id"],
        thread=row["thread"],
        projectID=row["projectID"],
        run=row["run"],
        version=row["version"],
        metadata=row["metadata"],
    )


def destinations(w, source_id, targets):
    projects = {item["id"]: item for item in w.state["projects"]}
    for target in sorted(targets, key=lambda item: item["id"] is None):
        key = target["id"]
        if key == source_id:
            continue
        if key is None:
            if w.scope_available(w.state, None):
                yield target, None
        elif key in projects and projects[key]["name"] == target["name"]:
            yield target, w.project_name(projects[key])


def present(w, ui, row):
    if not available(w, row) or not w.flush():
        return
    tr = ui.tr
    initial = source(row)
    screen = (w.generation, w.page, w.project, w.task)
    dialog, col = w.modal(row["title"], height=390, width=450)
    status = ui.label(tr("Checking conversation…", "正在核对会话…"), "small", True)
    col.append(status)
    choices = ui.box(True, 6)
    col.append(choices)
    cancel = ui.button(tr("Cancel", "取消"), dialog.close)
    col.append(cancel)
    pending = False
    dialog.connect("close-request", lambda *_: pending)

    def current():
        return (
            not w.closed
            and dialog.get_visible()
            and not w.temp
            and not w.busy
            and screen == (w.generation, w.page, w.project, w.task)
            and any(
                source(t) == initial and available(w, t)
                for t in (w.state or {}).get("tasks", [])
                if t["id"] == row["id"]
            )
        )

    def failed():
        ui.clear(choices)
        status.set_text(
            tr(
                "Move not confirmed. Check the conversation and project access.",
                "未确认移动，请核对会话和项目权限。",
            )
        )
        w.refresh()

    def submit(target, title):
        nonlocal pending
        if w.busy or not dialog.get_visible():
            return
        if getattr(w, "copy_guard", None):
            dialog.close()
            return
        if not current() or not w.flush():
            failed()
            return
        # Invalidate any refresh launched under the old grant.
        active = w.snapshot and w.snapshot["thread"] == row["thread"] and w.project == row["projectID"]
        if active:
            w.remember()
        w.generation += 1
        generation = w.generation
        w.busy = True
        editable = w.input.get_editable()
        w.input.set_editable(False)
        pending = True
        cancel.set_sensitive(False)
        choices.set_sensitive(False)
        status.set_text(tr("Moving…", "正在移动…"))
        destination = target["id"]
        data = dict(
            initial,
            mode="moveThread",
            confirmed=True,
            destinationID=destination,
            revision=target["revision"],
            operationID=uid(),
        )

        def finish(reply):
            nonlocal pending
            pending = False
            cancel.set_sensitive(True)
            w.busy = False
            w.input.set_editable(editable)
            if w.generation != generation:
                failed()
                return
            if not reply or reply.get("task") != row["id"] or reply.get("projectID", False) != destination:
                failed()
                return
            if active:
                if w.reader.origin:
                    w.reader.close()
                w.close_inspector()
                w.snapshot = w.edit = w.saved_selection = None
                w.project = destination
                if destination:
                    w.expanded.add(destination)
                w.load_draft(moved=True)
                w.render()
                w.restore_scroll()
            w.refresh()
            dialog.close()
            result = ui.label(
                tr("Moved to ", "已移至") + title,
                "pill",
                halign=ui.gtk.Align.CENTER,
                valign=ui.gtk.Align.START,
                can_target=False,
                margin_top=8,
            )
            result.set_max_width_chars(38)
            old = getattr(w, "move_result", None)
            if old is not None:
                w.page_overlay.remove_overlay(old)
            w.move_result = result
            w.page_overlay.add_overlay(result)

            def hide():
                if not w.closed and w.move_result is result:
                    w.page_overlay.remove_overlay(result)
                    w.move_result = None
                return False

            ui.glib.timeout_add(2800, hide)

        w.async_call(lambda: w.call(**data), finish)

    def show(reply):
        if not dialog.get_visible():
            return
        if not current() or not reply:
            status.set_text(
                tr(
                    "Only finished text conversations without file or tool dependencies can move.",
                    "只能移动已完成且不依赖文件或工具的文字会话。",
                )
            )
            return
        status.set_text(
            tr("Only task ownership changes. Files stay in place.", "只更改任务归属，文件留在原处。")
        )
        for target, name in destinations(w, row["projectID"], reply["targets"]):
            title = name or tr("Personal Task", "个人任务")
            choices.append(
                ui.button(title, lambda t=target, n=title: submit(t, n), "folder" if name else "user-home")
            )
        if not choices.get_first_child():
            status.set_text(tr("No other workspace available.", "暂无其他可用工作区。"))

    w.async_call(lambda: w.call(**initial, mode="moveOptions"), show)
