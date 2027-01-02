# SPDX-License-Identifier: MPL-2.0
"""Local GTK preferences. No service settings, keys, grants or project scans."""

import fcntl
import os
import stat
from contextlib import contextmanager
from pathlib import Path

from store import Reject, check, decode, encode, uid, verify_root


_NAME = "desktop-preferences.json"
_HOLIDAY = "desktop-holidays.json"
_OPTIONS = {
    "theme": ("system", "light", "dark"),
    "language": ("system", "zh", "en"),
    "mode": ("agent", "chat", "plan"),
}
_DEFAULTS = {key: values[0] for key, values in _OPTIONS.items()}
_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_ERRORS = (OSError, Reject, ValueError, RecursionError)


@contextmanager
def _directory(root):
    identity = verify_root(root, True)
    fd = os.open(root, _DIR)
    try:
        st = os.fstat(fd)
        check((st.st_dev, st.st_ino) == identity)
        yield fd
    finally:
        os.close(fd)


def _record(fd, name, limit=4096):
    try:
        st = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    check(stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and st.st_nlink == 1)
    check(stat.S_IMODE(st.st_mode) == 0o600 and st.st_size <= limit)
    return st


def _document(fd, name, limit=4096):
    before = _record(fd, name, limit)
    if before is None:
        return {}, None
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as src:
        check(os.path.samestat(before, os.fstat(src.fileno())))
        raw = src.read(limit + 1)
    check(len(raw) == before.st_size)
    return decode(raw), before


def _read(fd):
    values, before = _document(fd, _NAME)
    check(all(k in _OPTIONS and v in _OPTIONS[k] for k, v in values.items()))
    return {**_DEFAULTS, **values}, before


def load(root):
    try:
        with _directory(root) as fd:
            return _read(fd)[0]
    except _ERRORS:
        # Do not overwrite an unreadable or newer file on startup or save.
        return _DEFAULTS.copy()


def save(root, previous, key, value):
    """Merge unrelated changes from another window. Never replace a bad record."""
    check(key in _OPTIONS and value in _OPTIONS[key])
    with _directory(root) as fd:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        current, before = _read(fd)
        check(current[key] in (previous[key], value), "conflict")
        current[key] = value
        _replace(root, fd, _NAME, current, before)
        return current


def _replace(root, fd, name, current, before, limit=4096):
    tmp = "." + name + "." + uid()
    out = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
    try:
        with os.fdopen(out, "wb") as dest:
            raw = encode(current)
            check(len(raw) <= limit)
            dest.write(raw)
            dest.flush()
            os.fsync(dest.fileno())
        after = _record(fd, name, limit)
        if before is None:
            check(after is None, "conflict")
        else:
            check(after is not None and os.path.samestat(before, after)
                  and before.st_ctime_ns == after.st_ctime_ns, "conflict")
        here = os.fstat(fd)
        check(verify_root(root, True) == (here.st_dev, here.st_ino))
        os.replace(tmp, name, src_dir_fd=fd, dst_dir_fd=fd)
    except BaseException:
        os.unlink(tmp, dir_fd=fd)
        raise


def themes(root, *, enabled=None, day=None, update=None):
    """Keep the local selection, packages and last played days in one atomic document."""
    limit = 8 * 1024 * 1024
    with _directory(root) as fd:
        if enabled is not None or day or update:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        value, before = _document(fd, _HOLIDAY, limit)
        if before is None:
            value = {"enabled": True, "played": []}
        value.setdefault("daily", "floe")
        packages = value.setdefault("packages", {})
        from theme_ambient import NAMES
        check(value.setdefault("ambient", "auto") in tuple(NAMES))
        check(value.keys() == {"enabled", "played", "daily", "packages", "ambient"})
        check(type(value["enabled"]) is bool and type(value["daily"]) is str)
        check(type(packages) is dict and all(type(v) is str and k.startswith("user:") for k, v in packages.items()))
        days = value["played"]
        check(type(days) is list and len(days) <= 32)
        check(all(type(d) is str and len(d) == 8 and d.isascii() and d.isdigit() for d in days))
        if update:
            update(value)
        elif enabled is not None and value["enabled"] != enabled:
            check(type(enabled) is bool)
            value["enabled"] = enabled
        elif day and (value["enabled"] or value["daily"].startswith("user:")) and day not in days:
            value["played"] = days[-31:] + [day]
        else:
            return value, False
        _replace(root, fd, _HOLIDAY, value, before, limit)
        return value, bool(day)


def language(saved, cli, system):
    requested = cli or saved["language"]
    if requested == "system":
        requested = system
    return "zh" if requested.lower().startswith("zh") else "en"


def theme(saved, cli, system_dark):
    requested = cli or saved["theme"]
    return bool(system_dark) if requested == "system" else requested == "dark"


def draft_mode(row, task, supported, saved):
    original = row.get("taskMode", "agent")
    if (task is not None or row.get("revision", False) is not None or row.get("legacy")
            or row.get("content") != "" or row.get("files") != [] or row.get("anchor") != 0
            or row.get("cursor") != 0 or row.get("mode") != "enqueue" or original != "agent"):
        return original
    # Keep a missing read-only mode visible. Window.enable blocks unsupported
    # modes and the existing picker lets the user explicitly select another.
    wanted = saved["mode"]
    if wanted not in supported and wanted not in ("chat", "plan"):
        return original
    return wanted


def usage(root):
    """Logical bytes of a fixed allowlist, including SQLite sidecars. Stat only."""
    counts = {"database": 0, "creative": 0, "preferences": 0}
    partial = False

    def count(directory, group, filename):
        nonlocal partial
        try:
            info = os.stat(filename, dir_fd=directory, follow_symlinks=False)
            check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid())
            check(info.st_dev == os.fstat(directory).st_dev)
            counts[group] += info.st_size
        except FileNotFoundError:
            pass
        except _ERRORS:
            partial = True

    suffixes = ("", "-wal", "-shm", "-journal")
    with _directory(root) as fd:
        for suffix in suffixes:
            count(fd, "database", "devices.sqlite3" + suffix)
        count(fd, "preferences", _NAME)
        count(fd, "preferences", _HOLIDAY)
        try:
            folder = os.open("creative", _DIR, dir_fd=fd)
            try:
                info = os.fstat(folder)
                check(info.st_uid == os.geteuid() and not info.st_mode & 0o077)
                check(info.st_dev == os.fstat(fd).st_dev)
                for suffix in suffixes:
                    count(folder, "creative", "boards.sqlite" + suffix)
            finally:
                os.close(folder)
        except FileNotFoundError:
            pass
        except _ERRORS:
            partial = True
    return counts, partial


def _size(value):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            return f"{value} B" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024


def mount(window, ui, dialog, general_card, storage_page):
    gtk, tr = ui.gtk, ui.tr
    controls = {}
    saved = window.preferences.copy()
    saving = False
    feedback = ui.label("", "small", True)
    feedback.set_visible(False)

    def add(title, widget, parent):
        line = ui.box(spacing=8)
        line.append(ui.label(title, wrap=True, hexpand=True))
        widget.update_property([gtk.AccessibleProperty.LABEL], [title])
        line.append(widget)
        parent.append(line)

    def dropdown(key, title, names):
        values = list(names)
        widget = gtk.DropDown.new_from_strings(list(names.values()))
        widget.set_selected(values.index(saved[key]))
        add(title, widget, general_card)
        controls[key] = widget

        def changed(*_):
            index = widget.get_selected()
            if index >= len(values) or values[index] == saved[key]:
                return
            if key == "mode" and values[index] not in window.task_modes():
                widget.set_selected(values.index(saved[key]))
                feedback.set_text(tr("Mode unavailable. Reopen settings.", "模式不可用，请重新打开设置。"))
                feedback.set_visible(True)
                return
            commit(key, values[index], lambda: widget.set_selected(values.index(saved[key])))

        widget.connect("notify::selected", changed)

    def commit(key, value, rollback):
        nonlocal saving
        if saving:
            return
        saving = True
        for control in controls.values():
            control.set_sensitive(False)
        previous = saved.copy()

        def applied(result):
            nonlocal saving
            if result is not None:
                # Only change the in-use preferences explicitly edited here.
                if key == "holiday":
                    window.holidays.refresh()
                else:
                    saved[key] = window.preferences[key] = result[key]
                if key == "theme":
                    window.dark = value == "dark"
                    window.theme()
            if dialog.get_visible():
                if result is None:
                    rollback()
                    feedback.set_text(tr("Could not save. Previous setting kept.", "保存失败，已保留原设置。"))
                feedback.set_visible(result is None)
                for name, control in controls.items():
                    control.set_sensitive(name != "mode" or len(modes) > 1)
            saving = False

        if key == "holiday":
            window.async_call(lambda: themes(window.root, enabled=value), applied)
        else:
            window.async_call(lambda: save(window.root, previous, key, value), applied)

    def toggle(widget, *_):
        if widget.get_active() != window.dark:
            commit("theme", "dark" if widget.get_active() else "light", lambda: widget.set_active(window.dark))

    switch = gtk.Switch(active=window.dark, valign=gtk.Align.CENTER)
    add(tr("Dark appearance", "深色外观"), switch, general_card)
    controls["theme"] = switch
    switch.connect("notify::active", toggle)
    if hasattr(window, "holidays"):
        import theme_panel
        theme_panel.mount(window, ui, dialog, general_card, add, controls, commit)
    dropdown("language", tr("Language on restart", "语言（重启生效）"),
             {"system": tr("System", "跟随系统"), "zh": "中文", "en": "English"})
    supported = window.task_modes()
    modes = {k: window.mode_names[k] for k in supported if k in _OPTIONS["mode"]}
    if saved["mode"] not in modes:
        modes[saved["mode"]] = tr("Unavailable", "不可用")
    dropdown("mode", tr("New task mode", "新任务默认模式"), modes)
    controls["mode"].set_sensitive(len(modes) > 1)
    general_card.append(feedback)
    dialog.connect("close-request", lambda *_: saving)

    card = ui.box(True, 12)
    card.add_css_class("card")
    storage_page.append(card)
    if hasattr(window, "location"):
        controls["location"] = _location(window, ui, dialog, card)
    sizes = {}
    for key, name in (
        ("database", tr("Local database", "本机数据库")),
        ("creative", tr("Canvases", "画布")),
        ("preferences", tr("Preferences", "偏好设置")),
        ("total", tr("Total", "合计")),
    ):
        sizes[key] = ui.label("—")
        add(name, sizes[key], card)
    message = ui.label("", "small", True)
    card.append(message)
    generation = 0

    def refresh(*_):
        nonlocal generation
        generation += 1
        version = generation
        reload_button.set_sensitive(False)
        message.set_visible(True)
        message.set_text(tr("Calculating…", "正在统计…"))
        for amount in sizes.values():
            amount.set_text("—")

        def show(result):
            if version != generation or not dialog.get_visible() or not storage_page.get_mapped():
                return
            reload_button.set_sensitive(True)
            if result is None:
                message.set_text(tr("Storage unavailable", "无法读取存储用量"))
                return
            counts, partial = result
            for key, value in counts.items():
                sizes[key].set_text(_size(value))
            sizes["total"].set_text(_size(sum(counts.values())))
            message.set_visible(partial)
            if partial:
                message.set_text(tr("Some items were skipped.", "部分项目未计入。"))

        window.async_call(lambda: usage(window.root), show)

    def archive():
        if saving or window.busy or window.temp or not window.state or not window.flush():
            message.set_visible(True)
            message.set_text(tr("Return to the task and try again.", "请先返回任务再试。"))
            return
        window.show_center()
        if window.page == "center":
            window.filter_center(True)
            dialog.close()

    reload_button = ui.button(tr("Refresh", "刷新"), refresh, "view-refresh")
    card.append(reload_button)
    archived = ui.button(tr("Archived tasks", "已归档任务"), archive, "folder")
    archived.set_sensitive(not window.temp)
    storage_page.append(archived)
    storage_page.connect("map", refresh)
    if storage_page.get_mapped():
        refresh()
    return dict(controls, archive=archived, database=sizes['database'], creative=sizes['creative'],
                preferences=sizes['preferences'])


def _location(window, ui, dialog, card):
    gtk, tr, location = ui.gtk, ui.tr, window.location
    title = ui.label(tr("Work and data folder", "工作与数据目录"), "title")
    card.append(title)
    card.append(ui.label(str(window.root), wrap=True, selectable=True))
    if not location:
        card.append(ui.label(tr("This session uses a custom startup folder.",
                                "当前使用启动参数指定的目录。"), "small", True))
        return title
    card.append(ui.label(tr(
        "Includes the database, tasks, drafts and canvases. Project folders stay in place. "
        "Quit all windows, then restart the device service to move. A copy stays on the original drive when switching drives.",
        "包含数据库、任务、草稿和画布。项目文件夹保持原位。请退出所有窗口，再重启设备服务进行迁移。跨盘时会在原盘保留备份。"
    ), "small", True))
    status = ui.label("", "small", True, selectable=True)
    card.append(status)
    actions = ui.box(True, 6)
    card.append(actions)

    def render(state):
        if not dialog.get_visible():
            return
        actions.set_sensitive(True)
        if state is None:
            status.set_text(tr("Cannot move here. Choose a writable folder outside projects with a shorter path "
                               "and no existing floe-linux folder.",
                               "无法迁移。请选择项目以外、路径较短、可写且没有 floe-linux 子目录的位置。"))
            return
        pending = "parent" in state
        cancel.set_visible(pending)
        reset.set_visible(not pending and window.root != location.default)
        choose.set_visible(not pending)
        if pending:
            status.set_text(tr("Pending move to ", "待迁移至 ") + str(Path(state["parent"]) / location.default.name))
        elif state.get("failed"):
            status.set_text(tr("Move failed. Still using the original folder. Check space and permissions.",
                               "迁移失败，仍在使用原目录。请检查空间与权限。"))
        else:
            status.set_text("")

    def schedule(parent):
        actions.set_sensitive(False)
        window.async_call(lambda: location.schedule(window.root, parent), render)

    def pick():
        chooser = gtk.FileChooserNative.new(
            tr("Choose a parent folder for floe-linux", "选择用于存放 floe-linux 的上级目录"),
            dialog, gtk.FileChooserAction.SELECT_FOLDER,
            tr("Schedule move", "安排迁移"), tr("Cancel", "取消"))
        chooser.set_modal(True)

        def chosen(picker, result):
            file = picker.get_file() if result == gtk.ResponseType.ACCEPT else None
            picker.destroy()
            if file and dialog.get_visible():
                if file.is_native() and file.get_path():
                    schedule(Path(file.get_path()))
                else:
                    render(None)

        chooser.connect("response", chosen)
        chooser.show()

    choose = ui.button(tr("Choose folder…", "选择目录…"), pick, "folder")
    reset = ui.button(tr("Move back to default", "迁回默认目录"), lambda: schedule(location.default.parent))
    cancel = ui.button(tr("Cancel move", "取消迁移"), lambda: schedule(None))
    for widget in (choose, reset, cancel):
        actions.append(widget)
        widget.set_visible(False)
    window.async_call(location.read, render)
    return title
