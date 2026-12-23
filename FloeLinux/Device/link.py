# SPDX-License-Identifier: MPL-2.0
"""Iroh 1.2 C ABI v1. An endpoint may be shared. A Connection has a single caller."""

import ctypes as c
import json
import os
import stat
from pathlib import Path

from store import check, encode, endpoint, https

P, S, U, T, I = c.c_void_p, c.c_char_p, c.c_size_t, c.c_uint64, c.c_int32
OUT, LEN = c.POINTER(P), c.POINTER(U)


class LinkError(Exception):
    pass


def ok(code):
    if code:
        raise LinkError(code)


def native(path):
    lib = c.CDLL(str(Path(path).resolve(strict=True)))
    functions = dict(
        link_abi_version=[],
        link_string_free=[P],
        link_buffer_free=[P, U],
        canonical_endpoint_id=[S, OUT],
        endpoint_create=[S, U, c.c_uint32, S, S, OUT],
        endpoint_id=[P, OUT],
        endpoint_address=[P, I, OUT],
        endpoint_relay_urls=[P, OUT],
        endpoint_listening_port=[P, c.POINTER(c.c_uint16)],
        endpoint_free=[P],
        endpoint_accept=[P, T, OUT],
        endpoint_connect=[P, S, T, OUT],
        connection_remote_id=[P, OUT],
        connection_free=[P],
        connection_accept_request=[P, T, OUT, LEN],
        connection_respond=[P, S, U],
        connection_discard=[P],
        connection_request=[P, S, U, T, OUT, LEN],
    )
    for name, args in functions.items():
        fn = getattr(lib, "floe_" + name)
        fn.argtypes = args
        fn.restype = None if name in ("link_string_free", "link_buffer_free", "connection_free") else I
    check(lib.floe_link_abi_version() == 1, "unsupportedVersion")
    return lib


def string(lib, fn, *args):
    out = P()
    ok(fn(*args, c.byref(out)))
    try:
        return json.loads(c.string_at(out))
    finally:
        lib.floe_link_string_free(out)


def identity(root):
    path = root / "identity"
    if not os.path.lexists(path):
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(os.urandom(32))
            f.flush()
            os.fsync(fd)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(fd)
        check(
            stat.S_ISREG(st.st_mode)
            and st.st_nlink == 1
            and st.st_uid == os.geteuid()
            and stat.S_IMODE(st.st_mode) == 0o600
            and st.st_size == 32,
            "notShared",
        )
        return f.read(32)


class Endpoint:
    def __init__(self, lib, root, relay, loopback=False):
        self.lib, self.ptr = lib, P()
        mode = {"off": 0, "public": 1}.get(relay, 2)
        custom = https(relay).encode() if mode == 2 else None
        self.loopback = loopback
        check(not loopback or mode == 0)
        bind = b"127.0.0.1:0" if loopback else None
        ok(lib.floe_endpoint_create(identity(root), 32, mode, custom, bind, c.byref(self.ptr)))
        try:
            self.id = endpoint(string(lib, lib.floe_endpoint_id, self.ptr))
            self.relays = string(lib, lib.floe_endpoint_relay_urls, self.ptr)
            port = c.c_uint16()
            ok(lib.floe_endpoint_listening_port(self.ptr, c.byref(port)))
            self.port = port.value
        except BaseException:
            self.close()
            raise

    def address(self):
        addr = string(self.lib, self.lib.floe_endpoint_address, self.ptr, 1)
        if self.loopback:
            addr["directAddresses"] = ["127.0.0.1:" + str(self.port)]
        return addr

    def connect(self, address, timeout=2500):
        ptr = P()
        ok(self.lib.floe_endpoint_connect(self.ptr, encode(address), timeout, c.byref(ptr)))
        conn = Connection(self.lib, ptr)
        if conn.peer != endpoint(address["endpointID"]):
            conn.close()
            raise LinkError(-8)
        return conn

    def accept(self):
        ptr = P()
        ok(self.lib.floe_endpoint_accept(self.ptr, 700, c.byref(ptr)))
        return Connection(self.lib, ptr)

    def close(self):
        if self.ptr:
            self.lib.floe_endpoint_free(self.ptr)
            self.ptr = None


class Connection:
    def __init__(self, lib, ptr):
        self.lib, self.ptr = lib, ptr
        try:
            self.peer = endpoint(string(lib, lib.floe_connection_remote_id, ptr))
        except BaseException:
            self.close()
            raise

    def receive(self, data=None, timeout=3000):
        out, size = P(), U()
        if data is None:
            ok(self.lib.floe_connection_accept_request(self.ptr, timeout, c.byref(out), c.byref(size)))
        else:
            check(0 < len(data) <= 1048576, "tooLarge")
            ok(self.lib.floe_connection_request(self.ptr, data, len(data), timeout, c.byref(out), c.byref(size)))
        try:
            check(0 < size.value <= 1048576)
            return c.string_at(out, size.value)
        finally:
            self.lib.floe_link_buffer_free(out, size)

    def respond(self, data):
        ok(self.lib.floe_connection_respond(self.ptr, data, len(data)))

    def close(self):
        if self.ptr:
            self.lib.floe_connection_free(self.ptr)
            self.ptr = None
