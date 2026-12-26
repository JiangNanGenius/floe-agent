# SPDX-License-Identifier: MPL-2.0
"""User-initiated handoff to one verified Linux PuTTY configuration dialog."""

import errno
import hashlib
import os
import re
import stat
import subprocess
import sys
from contextlib import contextmanager

# Ubuntu noble / universe, amd64, putty 0.81-1. Digest of the ELF, not the .deb.
_PROGRAM = "/usr/bin/putty"
_SIZE = 1354744
_SHA256 = "c3fe99333023ff2841c3d84640bc9258528825cf59b800188beab3142a007c4a"
_ERRORS = (OSError, ValueError, KeyError, AttributeError, NotImplementedError)


def _require(condition):
    if not condition:
        raise ValueError("Unavailable")


def _identity(info):
    _require(stat.S_ISREG(info.st_mode) and info.st_uid == info.st_gid == 0
             and stat.S_IMODE(info.st_mode) == 0o755 and info.st_nlink == 1
             and info.st_size == _SIZE)
    return (info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns)


def _context():
    import pwd

    _require(sys.platform == "linux" and os.uname().machine == "x86_64" and sys.maxsize > 2**32)
    uid, gid = os.getuid(), os.getgid()
    _require(uid > 0 and gid > 0 and os.getresuid() == (uid,) * 3 and os.getresgid() == (gid,) * 3)
    display = os.environ.get("DISPLAY", "")
    _require(re.fullmatch(r":[0-9]{1,5}(?:\.[0-9]{1,3})?", display))
    # Do not pass custom authority paths, agent sockets, HOME overrides or PuTTY settings.
    auth = os.environ.get("XAUTHORITY")
    if auth:
        _require(auth == os.path.join(pwd.getpwuid(uid).pw_dir, ".Xauthority"))
    return display, uid, gid


def _path():
    for path in ("/", "/usr", "/usr/bin"):
        item = os.lstat(path)
        _require(stat.S_ISDIR(item.st_mode) and item.st_uid == 0 and not item.st_mode & 0o6022)
    return _identity(os.lstat(_PROGRAM))


def _verify_fd(fd, expected):
    _require(_identity(os.fstat(fd)) == expected and _path() == expected)
    try:
        os.getxattr(fd, "security.capability")
    except OSError as err:
        _require(err.errno == errno.ENODATA)
    else:
        raise ValueError("File capabilities")
    # Keep the parent's descriptor open across exec, without inheriting it.
    ref = f"/proc/{os.getpid()}/fd/{fd}"
    _require(_identity(os.stat(ref)) == expected and os.access(ref, os.X_OK))
    return ref


@contextmanager
def _opened():
    identity = _path()
    fd = os.open(_PROGRAM, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    try:
        yield fd, identity, _verify_fd(fd, identity)
    finally:
        os.close(fd)


def probe():
    """Background only. Return an identity, never a descriptor or configuration."""
    try:
        context = _context()
        with _opened() as (fd, identity, _):
            digest = hashlib.sha256()
            left = _SIZE
            while left:
                chunk = os.read(fd, min(left, 65536))
                _require(chunk)
                left -= len(chunk)
                digest.update(chunk)
            _require(not os.read(fd, 1) and digest.hexdigest() == _SHA256)
            _verify_fd(fd, identity)
            return context, identity
    except _ERRORS:
        return None


def _launch(checked):
    """Final short GTK turn. The caller already rehashed and checked the active page."""
    context, identity = checked
    _require(context == _context())
    with _opened() as (_, current, ref):
        _require(current == identity)
        # The exec path identifies the verified inode. Only the standard argv[0]
        # reaches PuTTY. Popen waits for exec, not for the user to close PuTTY.
        return subprocess.Popen(
            [_PROGRAM], executable=ref, shell=False, cwd="/",
            env={"DISPLAY": context[0], "LANG": "C.UTF-8", "PATH": "/usr/bin:/bin"},
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            close_fds=True, start_new_session=True, umask=0o077,
        )


class SerialPage:
    def __init__(self, tool, index, approved):
        self.tool, self.index, self.approved = tool, index, approved
        self.page = page = tool.panels[index]
        self.request = None
        self.ready = False
        ui, tr = tool.ui, tool.ui.tr
        page.append(ui.label(tr("In PuTTY, select Serial, enter the port and speed, then click Open.",
                                "请在 PuTTY 中选择 Serial，填写端口和速率，再点 Open。"), "small", True))
        self.start = ui.button(tr("Open PuTTY configuration", "打开 PuTTY 配置"), self.open)
        self.stop = ui.button(tr("Cancel", "取消"), self.cancel)
        self.note = ui.label("", wrap=True)
        for widget in (self.start, self.stop, self.note):
            page.append(widget)
        self.clear()
        tool.interrupt[index] = self.clear
        page.connect("map", self.check)
        page.connect("unmap", self.clear)
        tool.dialog.connect("unrealize", self.clear)

    def active(self):
        window = self.tool.window
        return (not self.tool.jobs.closed and not window.closed and window.page == "tools"
                and window.tools.active is self.tool and window.tools.serial is self.approved
                and self.tool.index == self.index and self.page.get_mapped()
                and self.tool.dialog.get_visible())

    def clear(self, *_):
        if self.request is not None and self.tool.index == self.index:
            self.tool.jobs.cancel()
        self.request = None
        self.ready = False
        self.start.set_visible(False)
        self.stop.set_visible(False)
        self.note.set_text("")

    def cancel(self):
        if self.active() and self.request is not None and self.stop.get_visible():
            self.clear()
            self.check()

    def open(self):
        if self.active() and self.ready and self.request is None and self.start.get_mapped():
            self.check(launch=True)

    def check(self, *_, launch=False):
        if not self.active() or self.request is not None:
            return
        self.ready = False
        request = self.request = object()
        ui = self.tool.ui
        # Keep the disabled button in place so a double click cannot hit Cancel.
        self.start.set_sensitive(False)
        self.start.set_visible(launch)
        self.stop.set_visible(launch)
        self.note.set_text(ui.tr("Checking PuTTY…", "正在核对 PuTTY…"))

        def finish(value, problem):
            if self.request is not request or not self.active():
                return
            self.request = None
            self.stop.set_visible(False)
            self.start.set_visible(False)
            if problem or value is None or value != self.approved:
                self.note.set_text(ui.tr("PuTTY is unavailable. Reopen the toolbox to check again.",
                                         "PuTTY 不可用，请重新打开工具箱再检查。"))
                return
            if not launch:
                self.ready = True
                self.start.set_sensitive(True)
                self.start.set_visible(True)
                self.note.set_text("")
                return
            try:
                process = _launch(value)
            except _ERRORS + (subprocess.SubprocessError,):
                self.note.set_text(ui.tr("Could not start PuTTY.", "未能启动 PuTTY。"))
                return
            # Reap without retaining the page or terminating the user's application.
            ui.glib.timeout_add(1000, lambda: process.poll() is None)
            self.note.set_text(ui.tr("Launch requested. Check the PuTTY window.",
                                     "已请求启动，请查看 PuTTY 窗口。"))

        self.tool.jobs.run(lambda event, _: None if event.is_set() else probe(), finish)
