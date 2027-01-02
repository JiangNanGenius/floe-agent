# SPDX-License-Identifier: MPL-2.0
"""One boot location for the GTK client, service and local device commands."""

import contextlib
import ctypes
import fcntl
import os
import shutil
import socket
import sqlite3
import stat
import sys
import tempfile
from pathlib import Path

from store import Reject, Store, check, decode, encode, uid, verify_root


def default_root():
    return Path.home() / ".local/state/floe-linux"


def _rename(source, target):
    # No check-then-replace, even if a folder appears during a long copy.
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        result = libc.renamex_np(os.fsencode(source), os.fsencode(target), 4)
    else:
        result = libc.renameat2(-100, os.fsencode(source), -100, os.fsencode(target), 1)
    if result:
        raise OSError(ctypes.get_errno(), "Cannot move data folder")


def _stamp(path):
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and path.resolve(strict=True) == path, "unsafeLocation")
    return [os.statvfs(path).f_fsid, info.st_ino]


def _validate(root):
    verify_root(root, True)
    info = (root / "devices.sqlite3").lstat()
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
          and stat.S_IMODE(info.st_mode) == 0o600, "unsafeLocation")
    return [*_stamp(root), info.st_ino]


def _check_target(source, parent):
    target = parent / default_root().name
    check(parent.is_absolute() and parent != Path("/") and source != target
          and source not in target.parents and target not in source.parents
          and not os.path.lexists(target) and os.access(parent, os.W_OK | os.X_OK)
          and len(os.fsencode(target / "control.sock")) < 108, "unsafeLocation")
    control = default_root().with_name(".floe-linux-location")
    check(control not in target.parents, "unsafeLocation")
    _stamp(parent)
    # Check grants again at startup. A project may have been added after selection.
    with Store(source).tx() as db:
        for (name,) in db.execute("SELECT root FROM grants"):
            project = Path(name)
            check(target != project and project not in target.parents and target not in project.parents,
                  "projectOverlap")
    return target


def _verify_copy(source, copy):
    check(set(os.listdir(source)) == set(os.listdir(copy)), "copyFailed")
    for name in os.listdir(source):
        a, b = source / name, copy / name
        info = a.lstat()
        check(info.st_mode == b.lstat().st_mode and info.st_dev == source.stat().st_dev, "copyFailed")
        if stat.S_ISDIR(info.st_mode):
            _verify_copy(a, b)
        elif stat.S_ISLNK(info.st_mode):
            check(os.readlink(a) == os.readlink(b), "copyFailed")
        else:
            check(stat.S_ISREG(info.st_mode), "copyFailed")
            with a.open("rb") as old, b.open("rb") as new:
                while True:
                    chunk = old.read(1024 * 1024)
                    check(chunk == new.read(1024 * 1024), "copyFailed")
                    if not chunk:
                        break
                os.fsync(new.fileno())


class Location:
    """Keep a shared lease for the whole process, including offline GTK writes."""

    def __init__(self):
        self.default = default_root()
        self.control = self.default.with_name(".floe-linux-location")
        self.record = self.control / "location.json"

    def read(self):
        try:
            info = self.record.lstat()
        except FileNotFoundError:
            return dict(root=str(self.default))
        check(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
              and info.st_nlink == 1 and info.st_size <= 32768, "unsafeLocation")
        state = decode(self.record.read_bytes())
        check(isinstance(state.get("root"), str) and Path(state["root"]).is_absolute()
              and Path(state["root"]).name == self.default.name
              and isinstance(state.get("stamp"), list)
              and ("parent" not in state or (isinstance(state["parent"], str)
                   and Path(state["parent"]).is_absolute() and isinstance(state.get("folder"), list))),
              "unsafeLocation")
        return state

    def _save(self, state):
        with tempfile.NamedTemporaryFile(dir=self.control, delete=False) as temp:
            try:
                temp.write(encode(state))
                temp.flush()
                os.fsync(temp.fileno())
                os.replace(temp.name, self.record)
            finally:
                Path(temp.name).unlink(missing_ok=True)

    @contextlib.contextmanager
    def _lock(self, name):
        self.control.mkdir(mode=0o700, exist_ok=True)
        verify_root(self.control, True)
        fd = os.open(self.control / name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            info = os.fstat(fd)
            check(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1)
            yield fd
        finally:
            os.close(fd)

    def schedule(self, root, parent):
        with self._lock("settings") as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            state = self.read()
            stamp = _validate(root)
            check(str(root) == state["root"] and state.get("stamp", stamp) == stamp, "locationChanged")
            state = dict(root=str(root), stamp=stamp)
            if parent is not None:
                _check_target(root, parent)
                state.update(parent=str(parent), folder=_stamp(parent))
            self._save(state)
            return state

    @contextlib.contextmanager
    def session(self, requested):
        if requested.absolute() != self.default or not self.default.parent.exists():
            yield requested
            return
        with self._lock("users") as fd:
            # The GTK and service entry points may start concurrently. Neither
            # may open SQLite before the exclusive mover has committed.
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                fcntl.flock(fd, fcntl.LOCK_SH)
            else:
                state = self.read()
                if "parent" in state:
                    self._apply(state)
                fcntl.flock(fd, fcntl.LOCK_SH)
            state = self.read()
            root = Path(state["root"])
            if "stamp" in state:
                check(_validate(root) == state["stamp"], "locationChanged")
            yield root

    def _apply(self, state):
        source, parent = Path(state["root"]), Path(state["parent"])
        target = parent / self.default.name
        if not os.path.lexists(source):
            # A same-volume rename completed immediately before interruption.
            check(_validate(target) == state["stamp"], "locationChanged")
            self._save(dict(root=str(target), stamp=state["stamp"]))
            return
        check(_validate(source) == state["stamp"], "locationChanged")
        try:
            check(_stamp(parent) == state["folder"])
            flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(source / "service.lock", flags, 0o600), "rb+") as lock:
                info = os.fstat(lock.fileno())
                check(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1)
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                check(not os.path.lexists(source / "control.sock"))
                _check_target(source, parent)
                with Store(source).tx() as db:
                    check(db.execute("PRAGMA quick_check").fetchall()[0][0] == "ok")
                cross = source.stat().st_dev != parent.stat().st_dev
                if cross:
                    # Test the actual filesystem before copying data. Keep the probe
                    # path shorter than the eventual control.sock.
                    with tempfile.TemporaryDirectory(prefix=".fl-", dir=parent) as probe:
                        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                            sock.bind(str(Path(probe) / "s"))
                    with tempfile.TemporaryDirectory(prefix=".floe-move-", dir=parent) as staging:
                        copy = Path(staging) / target.name
                        shutil.copytree(source, copy, symlinks=True)
                        _verify_copy(source, copy)
                        _validate(copy)
                        with Store(copy).tx() as db:
                            check(db.execute("PRAGMA quick_check").fetchall()[0][0] == "ok")
                        _rename(copy, target)
                else:
                    _rename(source, target)
                self._save(dict(root=str(target), stamp=_validate(target)))
        except (OSError, ValueError, RuntimeError, Reject, sqlite3.Error):
            # Never recreate an empty source after a successful rename.
            if not os.path.lexists(source):
                raise
            self._save(dict(root=str(source), stamp=state["stamp"], failed=True))
            return
        if cross:
            # Preserve the original bytes for recovery without blocking a return move.
            with contextlib.suppress(OSError):
                _rename(source, source.with_name(source.name + ".backup-" + uid()))
