# SPDX-License-Identifier: MPL-2.0
import contextlib
import os
import re
import stat

from store import check, text, uid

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


def read_file(grant, path, maximum=32 * 1024 * 1024):
    with parent(grant, path) as (fd, name):
        handle = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        with os.fdopen(handle, "rb", buffering=0) as stream:
            st = os.fstat(handle)
            check(
                stat.S_ISREG(st.st_mode)
                and st.st_nlink == 1
                and st.st_dev == grant["dev"]
                and st.st_uid == os.geteuid(),
                "notShared",
            )
            check(st.st_size <= maximum, "tooLarge")
            data = stream.read(maximum + 1)
            end = os.fstat(handle)
            check(len(data) == st.st_size == end.st_size and st.st_ctime_ns == end.st_ctime_ns, "conflict")
            return data


def create_file(grant, path, data):
    # Publish by link, without replacing a path that appeared during approval.
    with parent(grant, path) as (fd, name):
        temp = ".floe-" + uid()
        handle = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=fd)
        try:
            with os.fdopen(handle, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(handle)
            os.link(temp, name, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
        finally:
            os.unlink(temp, dir_fd=fd)
        os.fsync(fd)
