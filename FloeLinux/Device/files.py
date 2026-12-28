# SPDX-License-Identifier: MPL-2.0
import contextlib
import fcntl
import os
import re
import stat
from dataclasses import dataclass

from store import Reject, check, decode, digest, encode, text, uid

DENY = re.compile(
    r"(^\.|~$|(?:credential|secret|password|token|api[-_]?key|id_rsa|id_ed25519)|\.(?:pem|p12|pfx|key|kdbx|env|jks)$)",
    re.I,
)


@contextlib.contextmanager
def parent(grant, path):
    check(grant["files"], "notShared")
    parts = text(path, 4096).split("/")
    check(all(p and not DENY.search(p) and "\\" not in p and p.isprintable() for p in parts), "notShared")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open(grant["root"], flags)
    try:
        st = os.fstat(fd)
        check((st.st_dev, st.st_ino) == (grant["dev"], grant["ino"]), "notShared")
        for part in parts[:-1]:
            next_fd = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = next_fd
            check(os.fstat(fd).st_dev == grant["dev"], "notShared")
        yield fd, parts[-1]
    finally:
        os.close(fd)


def read_file(grant, path, maximum=32 * 1024 * 1024, *, versioned=False):
    with parent(grant, path) as (fd, name):
        handle = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        with os.fdopen(handle, "rb", buffering=0) as stream:
            return _read_opened(grant, stream, maximum, versioned=versioned)


def _read_opened(grant, stream, maximum, *, versioned=False, expected=None):
    """Read the caller's already open file, never resolve a path again."""
    handle = stream.fileno()
    st = os.fstat(handle)
    check(
        stat.S_ISREG(st.st_mode)
        and st.st_nlink == 1
        and st.st_dev == grant["dev"]
        and st.st_uid == os.geteuid(),
        "notShared",
    )
    check(st.st_size <= maximum, "tooLarge")
    if expected is not None:
        check((st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns) == expected, "conflict")
    data = stream.read(maximum + 1)
    end = os.fstat(handle)
    check(len(data) == st.st_size == end.st_size and st.st_ctime_ns == end.st_ctime_ns, "conflict")
    if versioned:
        return data, [st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns]
    return data


def check_tool_version(grant, path, version):
    """Rewalk the granted path. An open file can still outlive a rename or replacement."""
    with parent(grant, path) as (fd, name):
        st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        check(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid()
              and st.st_dev == grant["dev"], "notShared")
        check((st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns) == version, "conflict")


def read_tool_file(grant, path, maximum):
    """One bounded snapshot for the shared host. Never return a prefix as a complete file."""
    data, stamp = read_file(grant, path, maximum, versioned=True)
    version = tuple(stamp)
    check_tool_version(grant, path, version)
    return data, version


def create_file(grant, path, data):
    # Publish by link, without replacing a path that appeared during approval.
    with parent(grant, path) as (fd, name):
        return publish(fd, name, data)


def publish(fd, name, data):
    temp = ".floe-" + uid()
    handle = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=fd)
    try:
        with os.fdopen(handle, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(handle)
            identity = os.fstat(handle)
        os.link(temp, name, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
    finally:
        os.unlink(temp, dir_fd=fd)
    os.fsync(fd)
    return identity


EDIT_LIMIT = 32 * 1024  # Both texts must fit on the existing approval card, without clamping.


def read_revision(root, token):
    fd = os.open(token + ".revision.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(fd)
        check(
            stat.S_ISREG(info.st_mode)
            and info.st_uid == os.geteuid()
            and info.st_nlink == 1
            and stat.S_IMODE(info.st_mode) == 0o600
            and info.st_size <= 256 * 1024,
            "notShared",
        )
        revision = decode(f.read(256 * 1024))
    check(isinstance(revision.get("previousText"), str), "conflict")
    data = revision["previousText"].encode()
    check(len(data) <= EDIT_LIMIT and digest(data) == revision["before"], "conflict")
    return revision, data


def export_revision(state, approval):
    # Local owner only. The caller never supplies a path, even for the destination.
    token = uid(approval)
    root = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        revision, data = read_revision(root, token)
        name = token + ".original.txt"
        try:
            publish(root, name, data)
        except FileExistsError as exc:
            raise Reject("conflict") from exc
        return dict(file=name, digest=revision["before"], path=revision["path"], runID=revision["runID"])
    finally:
        os.close(root)


@dataclass(frozen=True)
class Revision:
    original: bytes
    device: int
    inode: int
    mode: int
    group: int
    modified: int
    changed: int

    @classmethod
    def read(cls, grant, fd):
        before = os.fstat(fd)
        check(
            stat.S_ISREG(before.st_mode)
            and before.st_uid == os.geteuid()
            and before.st_dev == grant["dev"]
            and before.st_nlink == 1
            and before.st_mode & stat.S_IWUSR
            and not before.st_mode & 0o7000,
            "notShared",
        )
        check(before.st_size <= EDIT_LIMIT, "tooLarge")
        if hasattr(os, "listxattr"):
            # Replacing this inode must not silently discard an ACL or security label.
            check(not os.listxattr(fd), "notShared")
        data = os.pread(fd, EDIT_LIMIT + 1, 0)
        after = os.fstat(fd)
        check(before.st_ctime_ns == after.st_ctime_ns and before.st_size == len(data), "conflict")
        check(not any(c < 32 and c not in (9, 10, 13) for c in data), "notShared")
        data.decode("utf-8")
        return cls(
            data,
            before.st_dev,
            before.st_ino,
            stat.S_IMODE(before.st_mode),
            before.st_gid,
            before.st_mtime_ns,
            before.st_ctime_ns,
        )


@contextlib.contextmanager
def edit_target(folder, name):
    info = os.stat(name, dir_fd=folder, follow_symlinks=False)
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "notShared")
    handle = os.open(name, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    try:
        check(os.path.samestat(info, os.fstat(handle)), "conflict")
        yield handle
    finally:
        os.close(handle)


def replacement_bytes(content):
    check(type(content) is str and len(content.encode()) <= EDIT_LIMIT, "tooLarge")
    check(not any(ord(c) < 32 and c not in "\t\r\n" for c in content))
    # An empty or invisible proposal must never look like an omitted preview.
    check(any(c.isprintable() and not c.isspace() for c in content))
    return content.encode()


def prepare_edit(grant, path, content):
    text(path, 1024)
    data = replacement_bytes(content)
    with parent(grant, path) as (folder, name), edit_target(folder, name) as handle:
        version = Revision.read(grant, handle)
    check(data != version.original, "conflict")
    return version


def apply_edit(grant, path, content, version, state, approval, run):
    """Called under the grant transaction. Never replace a concurrently installed name."""
    data = replacement_bytes(content)
    check(data != version.original, "conflict")
    with parent(grant, path) as (folder, name), edit_target(folder, name) as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check(Revision.read(grant, handle) == version, "conflict")
        # One private, durable preimage per approval. O_EXCL also fences a replay after a crash.
        token = uid(approval)
        backup = dict(
            runID=uid(run),
            projectID=grant["project"],
            path=path,
            previousText=version.original.decode(),
            before=digest(version.original),
            after=digest(data),
            mode=version.mode,
        )
        root = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            publish(root, token + ".revision.json", encode(backup))
        finally:
            os.close(root)
        stage = ".floe-" + token
        os.mkdir(stage, 0o700, dir_fd=folder)
        private = os.open(stage, os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY, dir_fd=folder)
        try:
            new = os.open("new", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=private)
            with os.fdopen(new, "wb") as stream:
                stream.write(data)
                stream.flush()
                if os.fstat(new).st_gid != version.group:
                    os.fchown(new, -1, version.group)
                os.fchmod(new, version.mode)
                os.fsync(new)
                identity = os.fstat(new)
            with parent(grant, path) as (current, _):
                check(os.path.samestat(os.fstat(current), os.fstat(folder)), "conflict")
            check(Revision.read(grant, handle) == version, "conflict")
            # Claim the old name before publishing. A plain replace after stat can
            # overwrite somebody else's save between those two operations.
            os.rename(name, "original", src_dir_fd=folder, dst_dir_fd=private)
            try:
                captured = os.stat("original", dir_fd=private, follow_symlinks=False)
                check(os.path.samestat(captured, os.fstat(handle)), "conflict")
                moved = Revision.read(grant, handle)
                check(
                    moved.original == version.original
                    and moved.modified == version.modified
                    and moved.mode == version.mode
                    and moved.group == version.group,
                    "conflict",
                )
                os.link("new", name, src_dir_fd=private, dst_dir_fd=folder, follow_symlinks=False)
                os.fsync(folder)
            except BaseException:
                # A new file may already occupy the name. Preserve both in that case.
                try:
                    os.link("original", name, src_dir_fd=private, dst_dir_fd=folder, follow_symlinks=False)
                except OSError as exc:
                    raise Reject("conflict") from exc
                os.unlink("original", dir_fd=private)
                raise
            os.unlink("original", dir_fd=private)
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink("new", dir_fd=private)
            os.close(private)
            with contextlib.suppress(OSError):
                os.rmdir(stage, dir_fd=folder)
            os.fsync(folder)
    return digest(data), identity
