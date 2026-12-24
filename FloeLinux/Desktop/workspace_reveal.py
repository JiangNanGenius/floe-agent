# SPDX-License-Identifier: MPL-2.0
"""Explicit local GTK handoff for directories or newly saved, verified Office copies."""

import os
import sqlite3
import stat
from pathlib import Path

from desktop_ops import binding
from files import parent
from library import excluded
from local_reading import OfficeCopy, identity, source
from store import Reject, Store, check, verify_root


def _dispatch(root, project, folder, path, stamp, active, launch, *, saved=None):
    """Revalidate a workbench grant on the worker, up to Gio handoff."""
    check(active(), "cancelled")
    store = Store(root)
    with store.tx() as db:
        grant = binding(store, db, project)
        check(grant["files"] and grant["root"] == folder, "notShared")
        base = Path(folder)
        check(base.is_absolute() and base != base.parent and not folder.startswith("//"), "notShared")
        if path is None:
            check(stamp is None)
            target = base
        else:
            check(isinstance(path, str) and path and stamp is not None)
            # Reuse exactly the read-only preview bounds, exclusions and digest.
            check(source(db, grant, path)[1] == stamp, "conflict")
            target = (base / path).parent
            check(target == base or base in target.parents, "notShared")
        check(active(), "cancelled")
        excluded(db, grant, path or "")
        if saved is not None:
            check(matches(saved, project, path, stamp), "conflict")
        uri = (base / path if saved else target).as_uri()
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
            if saved is not None:
                final = os.lstat(base / path)
                check(not final.st_mode & 0o7111 and os.path.samestat(final, info)
                      and (final.st_ctime_ns, final.st_mtime_ns) == tuple(stamp[1][2:]), "conflict")
            launch(uri)


def button(w, ui, project, status, *, path=None, stamp=None, current=lambda: True, dialog=None):
    """Attach only to a file-enabled project menu or a successfully loaded preview.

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
    failed = tr("Cannot open the file manager.", "无法打开文件管理器。")

    def clicked():
        nonlocal pending
        if pending is not None or not item.get_mapped() or w.closed:
            return
        if not allowed():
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
                if dialog is not None:
                    dialog.close()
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

        # The worker reports validation errors. Once submitted, only the
        # original Gio completion can dismiss its own menu.
        w.async_call(work, lambda result: None if result is True else finish(result or failed))

    name = (tr("Open in File Manager", "在文件管理器中打开") if path is None
            else tr("Show Containing Folder", "显示所在文件夹"))
    item = ui.button(name, clicked, "folder-open")
    item.connect("unmap", cancel)
    return item


_OFFICE = {
    ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
}


def matches(saved, pid, path, stamp):
    return (isinstance(saved, OfficeCopy) and path and Path(path).suffix.lower() in _OFFICE
            and (saved.project, saved.path, saved.stamp) == (pid, path, stamp))


def applications(gio, path):
    """Only local file handlers for this exact Office type. Never set a default."""
    mime = _OFFICE[Path(path).suffix.lower()]
    default = gio.AppInfo.get_default_for_type(mime, False)
    result = []
    for app in [default, *gio.AppInfo.get_all_for_type(mime)]:
        if not app or not (app.supports_files() or app.supports_uris()) or (app is not default and not app.should_show()):
            continue
        if not any(app.equal(other) for other, _ in result):
            result.append((app, app is default))
    return result


def open_with(w, ui, project, saved, status, current):
    """One preview only. Opening the chooser never launches a program."""
    gio, tr = ui.gio, ui.tr
    pid, folder = project["id"], project["folder"]
    title = tr("Open With…", "打开方式…")
    pending = None
    failed = tr("Could not open the copy. Check the file and app.", "无法打开副本，请检查文件和应用。")

    def allowed():
        row = next((p for p in (w.state or {}).get("projects", ()) if p["id"] == pid), None)
        return not w.closed and not w.busy and current() and row and row["folder"] == folder and row["files"]

    def choose():
        nonlocal pending
        if not item.get_mapped() or pending or not allowed() or not w.inspector.allowed():
            return
        dlg, page = w.modal(title, width=460, height=350)
        request = pending = gio.Cancellable()
        submitting = False
        page.append(ui.label(Path(saved.path).name, "title", wrap=True))
        note = ui.label(tr("Checking…", "正在核对…"), "small", wrap=True)
        page.append(note)

        def active():
            return pending is request and not request.is_cancelled() and allowed()

        def cancel(*_):
            nonlocal pending
            request.cancel()
            if pending is request:
                pending = None

        def watch():
            if pending is not request:
                return False
            if not active() or not item.get_mapped():
                dlg.close()
                return False
            return True

        dlg.connect("unrealize", cancel)
        ui.glib.timeout_add(100, watch)

        def finish(ok):
            if watch():
                dlg.close()
                status.set_text("" if ok else failed)
            return False

        def completed(app, result, *_):
            try:
                ok = app.launch_uris_finish(result)
            except (ui.glib.Error, OSError, TypeError, ValueError, AttributeError):
                ok = False
            ui.glib.idle_add(finish, ok)

        def send(app):
            nonlocal submitting
            if submitting or not active():
                return
            submitting = True
            page.set_sensitive(False)
            note.set_visible(True)
            note.set_text(tr("Checking…", "正在核对…"))

            def work():
                def launch(uri):
                    app.launch_uris_async([uri], None, request, completed)
                _dispatch(w.root, pid, folder, saved.path, saved.stamp, active, launch, saved=saved)
                return True

            w.async_call(work, lambda ok: None if ok else finish(False))

        def loaded(apps):
            if not watch():
                return
            if not apps:
                note.set_text(tr("No compatible app available.", "没有可用的兼容应用。"))
                return
            note.set_visible(False)
            for app, default in apps:
                name = app.get_display_name()
                if default:
                    name = tr("Default", "默认程序") + " · " + name
                page.append(ui.button(name, lambda handler=app: send(handler), "document-open"))

        w.async_call(lambda: applications(gio, saved.path), loaded)

    item = ui.button(title, choose, "document-open")
    item.connect("unmap", lambda *_: pending.cancel() if pending else None)
    return item
