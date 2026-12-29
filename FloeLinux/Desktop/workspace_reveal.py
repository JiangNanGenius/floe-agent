# SPDX-License-Identifier: MPL-2.0
"""Explicit local GTK handoff for folders, saved Office copies and selected data files."""

import os
import re
import sqlite3
import stat
from pathlib import Path

import document_preview as docs
from desktop_ops import binding
from files import DENY, parent
from library import excluded
from local_reading import OfficeCopy, duplicate_document, identity, source
from store import Reject, Store, check, verify_root


def _dispatch(root, project, folder, path, stamp, active, launch, *, saved=None, listing=None):
    """Revalidate a workbench grant on the worker, up to Gio handoff."""
    check(active(), "cancelled")
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        check(grant["files"] and grant["root"] == folder, "notShared")
        base = Path(folder)
        check(base.is_absolute() and base != base.parent and not folder.startswith("//"), "notShared")
        if path is None:
            check(stamp is None and listing is None and saved is None)
            target = base
        else:
            check(isinstance(path, str) and path and stamp is not None)
            if listing is not None:
                check(saved is None and supported(path))
                excluded(db, grant, path)
                check(_listed_file(grant, path, listing), "notShared")
            check(source(db, grant, path, for_open=listing is not None)[1] == stamp, "conflict")
            target = (base / path).parent
            check(target == base or base in target.parents, "notShared")
        check(active(), "cancelled")
        excluded(db, grant, path or "")
        if saved is not None:
            check(matches(saved, project, path, stamp), "conflict")
        direct = saved is not None or listing is not None
        uri = (base / path if direct else target).as_uri()
        check(uri.startswith("file:///") and not uri.startswith("file:////"), "notShared")
        # For a project, use the same dummy leaf as desktop_ops.browse.
        with parent(grant, path if path is not None else "entry") as (fd, leaf):
            if path is not None:
                check(identity(fd) == stamp[0], "conflict")
                info = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
                check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid())
                check([info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns] == stamp[1], "conflict")
            check(verify_root(root, True) == store.identity, "notShared")
            check(verify_root(base) == (grant["dev"], grant["ino"]), "notShared")
            check(target.resolve(strict=True) == target and os.path.samestat(target.lstat(), os.fstat(fd)),
                  "notShared")
            check(active(), "cancelled")
            if direct:
                final = os.lstat(base / path)
                check(not final.st_mode & 0o7111 and os.path.samestat(final, info)
                      and (final.st_ctime_ns, final.st_mtime_ns) == tuple(stamp[1][2:]), "conflict")
            launch(uri)


def button(w, ui, project, status, *, path=None, stamp=None, current=lambda: True, dismiss=None,
           terminal=None):
    """Bind the project menu, task directory or verified file preview to this view.

    current reads Python state only. GTK events cancel a pending action when
    the menu, preview or original window goes away.
    """
    gio, tr = ui.gio, ui.tr
    pid, folder = project["id"], project["folder"]
    context = (w.page, w.project, w.task, w.generation)
    pending = None

    def same_view():
        return not w.closed and context == (w.page, w.project, w.task, w.generation)

    def allowed():
        return same_view() and not w.busy and current() and any(
            p["id"] == pid and p["files"] and p["folder"] == folder
            for p in (w.state or {}).get("projects", ())
        )

    def cancel(*_):
        nonlocal pending
        if pending is not None:
            pending.cancel()
            pending = None
            item.set_sensitive(True)
            notice("")

    def notice(message):
        status.set_text(message)
        status.set_visible(bool(message))

    denied = tr("Folder unavailable. Check access and reload.", "目录不可用，请核对授权并刷新。")
    failed = (tr("Could not start XTerm in this folder.", "无法在此目录启动 XTerm。") if terminal else
              tr("Cannot open the file manager.", "无法打开文件管理器。"))

    def clicked():
        nonlocal pending
        if pending is not None or not item.get_mapped() or w.closed:
            return
        if not allowed() or (terminal and (w.temp or not w.inspector.allowed())):
            notice(denied)
            return
        request = pending = gio.Cancellable()
        item.set_sensitive(False)
        notice(tr("Checking…", "正在核对…"))

        def active():
            return not request.is_cancelled() and pending is request and allowed()

        def finish(error):
            nonlocal pending
            if pending is not request or request.is_cancelled():
                return False
            pending = None
            if w.closed or not item.get_mapped():
                return False
            item.set_sensitive(True)
            if not same_view():
                return False
            if not allowed():
                notice(denied)
            elif error:
                notice(error)
            else:
                notice("")
                if dismiss is not None:
                    dismiss()
            return False

        def completed(app, result, *_):
            try:
                ok = app.launch_uris_finish(result)
            except (ui.glib.Error, OSError, ValueError, TypeError, AttributeError):
                ok = False
            ui.glib.idle_add(finish, "" if ok else failed)

        def work():
            if not active():
                return denied
            try:
                if terminal:
                    return _open_terminal(w, ui, pid, folder, terminal, active, denied, failed)
                app = gio.AppInfo.get_default_for_type("inode/directory", False)
                if not app:
                    return failed

                def launch(uri):
                    # Select by directory MIME type only, never by the
                    # extension or URL scheme of a previewed file.
                    app.launch_uris_async([uri], None, request, completed)

                _dispatch(w.root, pid, folder, path, stamp, active, launch)
            except (OSError, Reject, sqlite3.Error, ValueError, RuntimeError):
                return denied
            except (ui.glib.Error, TypeError, AttributeError):
                return failed
            return True

        if terminal:
            # spawnv confirms process creation only. There is no command or retry.
            w.async_call(work, lambda result: finish("" if result is True else result or failed))
        else:
            # Only the original Gio completion can dismiss its own menu.
            w.async_call(work, lambda result: None if result is True else finish(result or failed))

    name = (tr("Open in File Manager", "在文件管理器中打开") if path is None
            else tr("Show Containing Folder", "显示所在文件夹"))
    if terminal:
        name = tr("Open in Terminal", "在终端中打开")
    item = ui.button(name, clicked, "utilities-terminal" if terminal else "folder-open")
    if terminal:
        item.set_focus_on_click(False)
        item.set_tooltip_text(tr("Open this folder in XTerm as your user. Agent permissions stay unchanged.",
                                 "以当前用户身份在 XTerm 中打开目录，不改变智能体权限。"))
    item.connect("unmap", cancel)
    return item


def _xterm():
    """Pin one standalone system terminal. No PATH, desktop file or command parsing."""
    import errno
    import re

    binary = "/usr/bin/xterm"
    try:
        uid, gid = os.getuid(), os.getgid()
        display = os.environ.get("DISPLAY", "")
        if (not uid or not gid or os.getresuid() != (uid,) * 3 or os.getresgid() != (gid,) * 3
                or not re.fullmatch(r":[0-9]+(?:\.[0-9]+)?", display)):
            return None
        for path in ("/", "/usr", "/usr/bin", binary):
            info = os.lstat(path)
            if info.st_uid != 0 or info.st_mode & 0o6022:
                return None
            if path != binary and not stat.S_ISDIR(info.st_mode):
                return None
        if not stat.S_ISREG(info.st_mode) or not os.access(binary, os.X_OK):
            return None

        def no_links(name, flags):
            return os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)

        with open(binary, "rb", opener=no_links) as executable:
            fd = executable.fileno()
            if not os.path.samestat(os.fstat(fd), info) or executable.read(4) != b"\x7fELF":
                return None
            # Reject file privileges even on ordinary mode 0755. Unknown is not a negative.
            try:
                os.getxattr(fd, "security.capability")
            except OSError as error:
                if error.errno != errno.ENODATA:
                    return None
            else:
                return None
            if os.fstat(fd).st_ctime_ns != info.st_ctime_ns:
                return None
        return binary, display, info.st_dev, info.st_ino, info.st_ctime_ns
    except (OSError, AttributeError, NotImplementedError):
        return None


def terminal_button(w, ui, project, status, *, directory=None, current=lambda: True, dismiss=None):
    """A project menu targets its root. Task Files targets the captured listing only."""
    import task_browser
    import task_inspector

    program = _xterm()
    if program is None:
        return ui.label(ui.tr("Terminal unavailable. Use a regular account with system XTerm and a local X display.",
                              "终端不可用，需要普通账户、系统 XTerm 及本机 X 显示。"), "small", True)
    task = task_inspector.owner(w) if directory is not None else None
    try:
        check(directory is None or task and task[0] == project["id"], "notShared")
        store = Store(w.root)
        owner = w.draft_owner(store), task_browser.identity(store.root)
        check(owner[0][-1] is not None, "notShared")
    except task_inspector.ERRORS:
        return ui.label(ui.tr("Folder unavailable. Reload to check access.",
                              "目录不可用，请刷新后核对授权。"), "small", True)

    def live():
        return (not w.temp and not w.composing and current() and (task is None or task == task_inspector.owner(w)))

    return button(w, ui, project, status, current=live, dismiss=dismiss,
                  terminal=(program, owner, task, directory))


def _open_terminal(w, ui, pid, folder, terminal, active, denied, failed):
    """Start XTerm with the validated directory as cwd. Pass no path or command in argv."""
    import pwd
    import task_browser
    import task_inspector
    import workspace_transfer

    program, owner, task, directory = terminal
    binary, display = program[:2]
    gio = ui.gio
    try:
        flags = gio.SubprocessFlags.STDOUT_SILENCE | gio.SubprocessFlags.STDERR_SILENCE
        launcher = gio.SubprocessLauncher.new(flags)
        env = ["PATH=/usr/bin:/bin", "LANG=C.UTF-8", "DISPLAY=" + display,
               "HOME=" + pwd.getpwuid(os.geteuid()).pw_dir]
        auth = os.environ.get("XAUTHORITY")
        if auth:
            if not os.path.isabs(auth):
                return failed
            env.append("XAUTHORITY=" + auth)
        launcher.set_environ(env)
    except (KeyError, OSError, ui.glib.Error, AttributeError, TypeError, ValueError):
        return failed
    try:
        store = Store(w.root)
        with store.tx(timeout=0.05) as db:
            check(active() and (w.draft_owner(store), task_browser.identity(store.root)) == owner, "cancelled")
            grant = binding(store, db, pid)
            check(grant["files"] == 1 and grant["root"] == folder, "notShared")
            relative = ""
            if task is not None:
                row = task_browser.access(store, db, task)
                check(row["grant"] == pid, "notShared")
                check(directory and directory[0] == pid, "conflict")
                relative = directory[1]
            base = Path(folder)
            check(base.is_absolute() and base != base.parent and not folder.startswith("//"), "notShared")
            excluded(db, grant, relative)
            with parent(grant, (relative + "/" if relative else "") + "entry") as (fd, _):
                if directory is not None:
                    check(directory == (pid, relative, workspace_transfer.folder_stamp(fd)), "conflict")
                target = base / relative
                check(target.resolve(strict=True) == target and os.path.samestat(target.lstat(), os.fstat(fd)),
                      "notShared")
                check(verify_root(base) == (grant["dev"], grant["ino"]), "notShared")
                check(verify_root(w.root, True) == store.identity, "notShared")
                check((w.draft_owner(store), task_browser.identity(store.root)) == owner, "notShared")
                # Pin the opened directory through child chdir, even if its name is reused.
                cwd = f"/proc/self/fd/{fd}"
                if program != _xterm() or not os.path.samestat(os.stat(cwd), os.fstat(fd)):
                    return failed
                launcher.set_cwd(cwd)
                check(active(), "cancelled")
                try:
                    launcher.spawnv([binary])
                except (ui.glib.Error, OSError, ValueError, TypeError, AttributeError):
                    return failed
                return True
    except task_inspector.ERRORS:
        return denied


_OFFICE = {
    ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
}

# A fixed document type, never an executable, arbitrary command or URL scheme.
_TYPES = {
    **_OFFICE,
    ".pdf": "application/pdf",
    ".dxf": "image/vnd.dxf",
    ".dwg": "image/vnd.dwg",
    ".step": "model/step",
    ".stp": "model/step",
}


def supported(path):
    return (isinstance(path, str) and path.isprintable() and ":" not in path
            and "\\" not in path and all(part and not DENY.search(part) for part in path.split("/"))
            and Path(path).suffix.lower() in _TYPES)


def _format(path, data):
    ext = Path(path).suffix.lower()
    if ext in _OFFICE:
        # Reuse the bounded package checks, including macro and embedded object rejection.
        check(docs.preview(Path(path).name, data)["kind"] == ext[1:])
    elif ext == ".pdf":
        check(re.match(rb"%PDF-[12]\.[0-9][\r\n]", data) and data[-1024:].rstrip().endswith(b"%%EOF"))
    elif ext == ".dxf":
        check(data.startswith(b"AutoCAD Binary DXF\r\n\x1a\0") or (
            re.match(rb"\s*0\s+SECTION\s+2\s+", data[:512]) and data[-512:].rstrip().endswith(b"EOF")))
    elif ext == ".dwg":
        check(re.match(rb"AC10(?:09|12|14|15|18|21|24|27|32)\x00", data))
    else:
        check(ext in (".step", ".stp") and data.startswith(b"ISO-10303-21;")
              and data[-512:].rstrip().endswith(b"END-ISO-10303-21;"))


def _local_mount(fd):
    # A native path alone does not distinguish NFS/GVfs from a local disk.
    # Use the opened directory's mount ID. Fail closed for unknown backends.
    with open(f"/proc/self/fdinfo/{fd}", "rb") as info:
        mount = next((line.split()[1] for line in info if line.startswith(b"mnt_id:")), None)
    check(mount, "notShared")
    with open("/proc/self/mountinfo", "rb") as mounts:
        record = next((line for line in mounts if line.startswith(mount + b" ")), b"")
    kind = record.partition(b" - ")[2].partition(b" ")[0]
    check(kind in (b"ext2", b"ext3", b"ext4", b"xfs", b"btrfs", b"tmpfs", b"f2fs", b"zfs"), "notShared")
    check(not os.fstatvfs(fd).f_flag & os.ST_RDONLY, "notShared")
    return mount


def _listed_file(grant, path, listing):
    """Return original-file eligibility. A read-only leaf may only be copied."""
    pid, folder, directory, versions = listing
    check(supported(path) and grant["grantID"] == pid and grant["files"]
          and path.rpartition("/")[0] == folder and path in versions, "notShared")
    with parent(grant, path) as (fd, name):
        check(identity(fd) == directory and os.fstat(fd).st_uid == os.geteuid(), "conflict")
        mount = _local_mount(fd)
        handle = os.open(name, os.O_PATH | os.O_NOFOLLOW, dir_fd=fd)
        try:
            info = os.fstat(handle)
            check(stat.S_ISREG(info.st_mode) and not info.st_mode & 0o7111 and info.st_nlink == 1
                  and info.st_uid == os.geteuid() and info.st_dev == grant["dev"]
                  and _local_mount(handle) == mount, "notShared")
            check([info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns] == versions[path], "conflict")
            if info.st_mode & stat.S_IWUSR and os.access(
                name, os.W_OK, dir_fd=fd, effective_ids=True, follow_symlinks=False
            ):
                return True
            # Only offer the existing create-only workflow in a writable folder.
            check(os.fstat(fd).st_mode & stat.S_IWUSR
                  and os.access(".", os.W_OK | os.X_OK, dir_fd=fd, effective_ids=True), "notShared")
            return False
        finally:
            os.close(handle)


def _inspect(root, project, folder, path, listing, active):
    check(active(), "cancelled")
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        check(grant["root"] == folder, "notShared")
        excluded(db, grant, path)
        writable = _listed_file(grant, path, listing)
        data, stamp = source(db, grant, path, for_open=True)
        check(stamp[:2] == (listing[2], listing[3][path]), "conflict")
    check(active(), "cancelled")
    _format(path, data)
    check(active(), "cancelled")
    return stamp, None if writable else data


def matches(saved, pid, path, stamp):
    return (isinstance(saved, OfficeCopy) and path and Path(path).suffix.lower() in _OFFICE
            and (saved.project, saved.path, saved.stamp) == (pid, path, stamp))


def applications(gio, path):
    """Only registered handlers for the exact document type. Never set a default."""
    mime = _TYPES[Path(path).suffix.lower()]
    default = gio.AppInfo.get_default_for_type(mime, False)
    result = []
    for app in [default, *gio.AppInfo.get_all_for_type(mime)]:
        if not app or not (app.supports_files() or app.supports_uris()) or (app is not default and not app.should_show()):
            continue
        if not any(app.equal(other) for other, _ in result):
            result.append((app, app is default))
    return result


def preview_supported(path, kind):
    return supported(path) and Path(path).suffix.lower() in _OFFICE and kind == Path(path).suffix[1:].lower()


def open_with(w, ui, project, saved, status, current, *, path=None, listing=None, preview_stamp=None,
              on_copy=None):
    """Use the original file-row checks for an Office preview, including read-only copy handling."""
    gio, tr = ui.gio, ui.tr
    pid, folder = project["id"], project["folder"]
    if preview_stamp is not None:
        check(saved is None and listing is None and supported(path) and Path(path).suffix.lower() in _OFFICE)
        directory, version, _ = preview_stamp
        listing = (pid, path.rpartition("/")[0], directory, {path: version})
    if listing is None:
        path = saved.path
    else:
        check(saved is None and supported(path))
    title = tr("Open With…", "打开方式…")
    pending = None
    failed = (tr("Could not open the file. Check access and reload.", "无法打开文件，请核对权限并刷新。")
              if listing is not None else
              tr("Could not open the copy. Check the file and app.", "无法打开副本，请检查文件和应用。"))

    def allowed():
        row = next((p for p in (w.state or {}).get("projects", ()) if p["id"] == pid), None)
        return not w.closed and not w.busy and current() and row and row["folder"] == folder and row["files"]

    def choose():
        nonlocal pending
        if not item.get_mapped() or pending or not w.inspector.allowed():
            return
        if not allowed():
            status.set_text(failed)
            return
        dlg, page = w.modal(title, width=460, height=350)
        request = pending = gio.Cancellable()
        submitting = False
        page.append(ui.label(Path(path).name, "title", wrap=True))
        if listing is not None:
            owner = next(p for p in w.state["projects"] if p["id"] == pid)
            page.append(ui.label(w.project_name(owner) + " · " + path, "small", wrap=True))
        note = ui.label(tr("Checking…", "正在核对…"), "small", wrap=True)
        page.append(note)
        if listing is not None:
            back = ui.button(tr("Cancel", "取消"), dlg.close)
            page.append(back)
            back.grab_focus()

        def active():
            return pending is request and not request.is_cancelled() and allowed()

        def cancel(*_):
            nonlocal pending
            if pending is request:
                pending = None
                request.cancel()
            return False  # Allow the window to close.

        def watch():
            if pending is not request:
                return False
            if not active() or not item.get_mapped():
                dlg.close()
                return False
            return True

        dlg.connect("close-request", cancel)
        dlg.connect("unrealize", cancel)
        ui.glib.timeout_add(100, watch)

        def finish(ok):
            if watch():
                dlg.close()
                if not ok:
                    status.set_text(failed)
                elif saved is not None:
                    status.set_text(tr("Open request sent for the copy. Reload to see its saved contents.",
                                       "已请求打开副本。重新加载可查看副本已保存的内容。"))
                elif preview_stamp is not None:
                    status.set_text(tr("Open request sent. Reload to see this file’s saved contents.",
                                       "已请求打开当前文件。重新加载可查看此文件已保存的内容。"))
                else:
                    status.set_text(tr("Open request sent for “{}”. Reload updates the list. Reopen the file to see edits.",
                                       "已请求打开“{}”。重新加载只更新列表，查看修改请重新打开文件。")
                                    .format(Path(path).name))
            return False

        def completed(app, result, *_):
            try:
                ok = app.launch_uris_finish(result)
            except (ui.glib.Error, OSError, TypeError, ValueError, AttributeError):
                ok = False
            ui.glib.idle_add(finish, ok)

        def send(app, stamp):
            nonlocal submitting
            if submitting or not active():
                return
            submitting = True
            page.set_sensitive(False)
            note.set_visible(True)
            note.set_text(tr("Checking…", "正在核对…"))

            def work():
                def launch(uri):
                    # The final file stat may have yielded to a close or navigation.
                    check(active(), "cancelled")
                    app.launch_uris_async([uri], None, request, completed)
                if listing is not None:
                    check(any(app.equal(other) for other, _ in applications(gio, path)), "notShared")
                _dispatch(w.root, pid, folder, path, stamp, active, launch, saved=saved, listing=listing)
                return True

            w.async_call(work, lambda ok: None if ok else finish(False))

        def copy_only(stamp):
            nonlocal submitting
            if submitting or not active():
                return
            submitting = True
            page.set_sensitive(False)
            note.set_text(tr("Copying…", "正在制作副本…"))

            def work():
                fresh, data = _inspect(w.root, pid, folder, path, listing, active)
                check(fresh == stamp and data is not None, "conflict")
                return duplicate_document(w.root, pid, path, dict(stamp=stamp, data=data),
                                          tr("copy", "副本"), active, for_open=True)

            def copied(target):
                if watch():
                    dlg.close()
                    if target:
                        if on_copy is not None:
                            message = tr("Saved “{}”. Locate the copy, then choose Open With on its row.",
                                         "已保存“{}”。请定位副本，再在副本行选择“打开方式”。")
                            if preview_stamp is not None:
                                message += tr(" This preview still shows the read-only file.",
                                              "当前仍预览只读文件。")
                        elif preview_stamp is not None:
                            message = tr("Saved “{}”. This preview still shows the read-only file. "
                                         "Go back and choose Open With on the copy.",
                                         "已保存“{}”。当前仍预览只读文件。请返回列表，在副本行选择“打开方式”。")
                        else:
                            message = tr("Saved “{}”. Reload the folder and choose Open With on the copy.",
                                         "已保存“{}”。请重新加载文件夹，在副本行选择“打开方式”。")
                        status.set_text(message.format(Path(target).name))
                        if on_copy is not None:
                            on_copy(stamp[0], path, target)
                    else:
                        status.set_text(tr("Copy not confirmed. Reload the folder.", "未确认复制结果，请刷新目录。"))
            w.async_call(work, copied)

        def inspect():
            if listing is None:
                return saved.stamp, False, applications(gio, path)
            stamp, data = _inspect(w.root, pid, folder, path, listing, active)
            check(preview_stamp is None or stamp == preview_stamp, "conflict")
            return stamp, data is not None, applications(gio, path)

        def loaded(result):
            if not watch():
                return
            if not result:
                if preview_stamp is not None:
                    note.set_text(tr("Cannot verify this preview. Check access and reload the file.",
                                     "无法核实当前预览，请检查权限并重新加载文件。"))
                    return
                note.set_text(failed if listing is None else tr(
                    "Check access and format. For remote or read-only locations, save a local copy first. "
                    "Files must be 16 MiB or smaller.",
                    "请核对权限和格式。远端或只读位置的文件请先另存到本机。文件上限为 16 MiB。"))
                return
            stamp, readonly, apps = result
            if not apps:
                note.set_text(tr("No compatible app available.", "没有可用的兼容应用。"))
                return
            if readonly:
                note.set_text(tr("This file is read-only. Save a copy in this folder to open it separately.",
                                 "文件只读。可先在当前文件夹制作副本，再单独打开。"))
                page.append(ui.button(tr("Save a Copy", "制作副本"), lambda: copy_only(stamp), "edit-copy"))
                return
            if saved is not None:
                note.set_text(tr("Only the saved copy will be sent to the app for editing.",
                                 "只会把另存的副本交给应用编辑。"))
            else:
                note.set_text(tr("The app can edit this file directly. Floe won’t make a copy.",
                                 "应用可直接修改所选文件。此次不会另建副本。"))
            for app, default in apps:
                name = app.get_display_name()
                if default:
                    name = tr("Default", "默认程序") + " · " + name
                page.append(ui.button(name, lambda handler=app: send(handler, stamp), "document-open"))

        w.async_call(inspect, loaded)

    compact = listing is not None and preview_stamp is None
    item = ui.button(title, choose, "document-open", only=compact)
    if compact:
        item.set_focus_on_click(False)
        caption = title + " · " + Path(path).name
        item.set_tooltip_text(caption)
        item.update_property([ui.gtk.AccessibleProperty.LABEL], [caption])
    item.connect("unmap", lambda *_: pending.cancel() if pending else None)
    return item
