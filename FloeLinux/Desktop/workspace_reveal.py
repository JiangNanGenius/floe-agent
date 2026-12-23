# SPDX-License-Identifier: MPL-2.0
"""Local GTK directory handoff. No shell, file opener or service endpoint."""

import os
import sqlite3
import stat
from pathlib import Path

from desktop_ops import binding
from files import parent
from library import excluded
from local_reading import identity, source
from store import Reject, Store, check, verify_root


def _dispatch(root, project, folder, path, stamp, active, launch):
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
        uri = target.as_uri()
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
