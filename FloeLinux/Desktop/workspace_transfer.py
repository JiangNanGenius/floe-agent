# SPDX-License-Identifier: MPL-2.0
"""Move a local desktop preview. No copy/delete fallback and no grant changes."""

import ctypes
import errno
import os
import stat
import sys
from pathlib import PurePosixPath

import history_attachment
from desktop_ops import binding
from files import DENY, edit_target, parent
from library import excluded
from local_reading import identity, source
from store import Reject, Store, check, decode, digest, text


def _exclusive():
    # Require both the libc API and filesystem support. Never emulate with
    # stat + rename: a newly created destination would be overwritten.
    check(sys.platform == "linux", "unavailable")
    rename = getattr(ctypes.CDLL(None, use_errno=True), "renameat2", None)
    check(rename is not None, "unavailable")
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int

    def commit(src, name, dst, leaf):
        if rename(src, os.fsencode(name), dst, os.fsencode(leaf), 1) == 0:  # RENAME_NOREPLACE
            return True
        code = ctypes.get_errno()
        if code == errno.EEXIST:
            return False
        if code in (errno.ENOSYS, errno.EOPNOTSUPP, errno.EINVAL, errno.EXDEV):
            raise Reject("unavailable")
        raise OSError(code, os.strerror(code))

    return commit


def _check_file(fd, folder, name, version, size):
    st = os.fstat(fd)
    check(
        stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid()
        and st.st_mode & stat.S_IWUSR and not st.st_mode & 0o7000,
        "notShared",
    )
    check(st.st_size == size and [st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns] == version, "conflict")
    current = os.stat(name, dir_fd=folder, follow_symlinks=False)
    check(os.path.samestat(current, st) and current.st_ctime_ns == st.st_ctime_ns, "conflict")
    return st


def _candidate(destination, index):
    if index == 1:
        return destination
    path = PurePosixPath(destination)
    return str(path.with_name(f"{path.stem} ({index}){path.suffix}"))


def draft_uses(items, path, version):
    check(isinstance(items, list) and len(items) <= 4, "conflict")
    for item in items:
        check(isinstance(item, dict) and isinstance(item.get("path"), str), "conflict")
        ref = item.get("version")
        if isinstance(ref, list) and ref[:2] == version[:2]:
            return True
        # A complete reference to a different inode cannot own a new file
        # at the old path. Keep the conservative path guard for legacy rows.
        if item["path"] == path and not history_attachment.complete(item):
            return True
    return False


def _protect_drafts(db, grant, path, version):
    # Hold the same write transaction through renameat2. Never read prompt
    # text or grant a formerly shared project access to an old attachment.
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_drafts'").fetchone():
        return
    source_path = PurePosixPath(grant["root"]) / path
    for row in db.execute("SELECT grantID,root FROM grants WHERE peer='workbench' AND files=1"):
        try:
            local = str(source_path.relative_to(row["root"]))
        except ValueError:
            continue
        for data, in db.execute(
            "SELECT CAST(json_object('files',json_extract(CAST(body AS TEXT),'$.files')) AS BLOB) "
            "FROM desktop_drafts WHERE grantID=?",
            (row["grantID"],),
        ):
            items = decode(data)["files"]
            if items is not None:
                check(not draft_uses(items, local, version), "inDraft")


def move(root, project, path, snapshot, destination, keep_both, active):
    """Use the original grant ID and local_reading snapshot. Return the committed relative path."""
    check(active(), "cancelled")
    check(type(keep_both) is bool and isinstance(snapshot, dict))
    check(type(snapshot.get("data")) is bytes and isinstance(snapshot.get("view"), dict))
    text(path, 1024)
    text(destination, 1024)
    check(path != destination, "conflict")
    leaf = destination.split("/")[-1]
    check(leaf and leaf.strip() == leaf and ":" not in leaf)
    store = Store(root)
    # BEGIN IMMEDIATE keeps grants stable across validation and publication.
    with store.tx() as db:
        grant = binding(store, db, project)
        excluded(db, grant, path)
        excluded(db, grant, destination)
        with parent(grant, path) as (src, name), parent(grant, destination) as (dst, _):
            check(all(os.fstat(fd).st_uid == os.geteuid() for fd in (src, dst)), "notShared")
            with edit_target(src, name) as handle:
                raw, stamp = source(db, grant, path)
                check(stamp == snapshot.get("stamp") and raw == snapshot["data"], "conflict")
                location, version, expected = stamp
                _protect_drafts(db, grant, path, version)
                check(identity(src) == location, "conflict")
                _check_file(handle, src, name, version, len(raw))
                rename = _exclusive()
                # Re-read from the pinned inode. ctime, mtime and the named
                # entry are checked again below, including after a collision.
                check(active(), "cancelled")
                check(digest(os.pread(handle, len(raw) + 1, 0)) == expected, "conflict")
                for index in range(1, 102 if keep_both else 2):
                    target = text(_candidate(destination, index), 1024)
                    if target == path:  # A numbered collision may be the source itself.
                        continue
                    current = binding(store, db, project)
                    excluded(db, current, path)
                    excluded(db, current, target)
                    check(active(), "cancelled")
                    with parent(current, path) as (again, _), parent(current, target) as (out, candidate):
                        check(identity(again) == location and identity(out) == identity(dst), "conflict")
                        check(len(os.fsencode(candidate)) <= os.fpathconf(dst, "PC_NAME_MAX"), "tooLarge")
                        before = _check_file(handle, src, name, version, len(raw))
                        if not rename(src, name, dst, candidate):
                            continue
                        moved = os.stat(candidate, dir_fd=dst, follow_symlinks=False)
                        check(os.path.samestat(moved, before), "conflict")
                        return target
                raise Reject("conflict")


def folder_stamp(fd):
    st = os.fstat(fd)
    check(st.st_uid == os.geteuid() and st.st_mode & stat.S_IWUSR and st.st_mode & stat.S_IXUSR, "notShared")
    return st.st_dev, st.st_ino, st.st_ctime_ns


def capture_folder(root, project, folder):
    """Bind the create action to the directory before the service lists it."""
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        excluded(db, grant, folder)
        with parent(grant, (folder + "/" if folder else "") + "entry") as (fd, _):
            return project, folder, folder_stamp(fd)


def folder_name(name):
    return (isinstance(name, str) and bool(name) and name.strip() == name and name.isprintable()
            and not any(c in name for c in "/\\:") and not DENY.search(name) and len(name.encode()) <= 255)


def create_folder(root, project, folder, snapshot, name, active):
    """Create one child only. Never create ancestors or reuse an existing name."""
    check(folder_name(name))
    path = text((folder + "/" if folder else "") + name, 1024)
    check(active(), "cancelled")
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        grant = binding(store, db, project)
        excluded(db, grant, path)
        with parent(grant, path) as (fd, leaf):
            check(snapshot == (project, folder, folder_stamp(fd)), "conflict")
            check(len(os.fsencode(leaf)) <= os.fpathconf(fd, "PC_NAME_MAX"), "tooLarge")
            check(active(), "cancelled")
            with parent(grant, path) as (current, _):
                check(folder_stamp(current) == snapshot[2], "conflict")
                os.mkdir(leaf, mode=0o700, dir_fd=fd)
            with parent(grant, path) as (again, _):
                check(identity(fd) == identity(again), "conflict")
                created = os.stat(leaf, dir_fd=again, follow_symlinks=False)
                check(stat.S_ISDIR(created.st_mode) and created.st_uid == os.geteuid(), "conflict")
    return path
