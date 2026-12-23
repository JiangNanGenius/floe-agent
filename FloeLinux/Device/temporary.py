# SPDX-License-Identifier: MPL-2.0
"""One local owner socket per temporary turn. No queue, spool or implicit retries."""

import contextlib
import os
import select
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import models
from store import Store, check, decode, digest, encode, now, text, uid

MAX_TURNS = 32
MAX_BYTES = 524288
MAX_REPLY = 131072


def validate(dialogue, sending):
    check(isinstance(dialogue, list) and 0 < len(dialogue) <= MAX_TURNS * 2)
    check(len(dialogue) % 2 == int(sending))
    check(len(encode(dialogue)) <= MAX_BYTES, "tooLarge")
    for i, message in enumerate(dialogue):
        check(type(message) is dict and set(message) == {"role", "content"})
        check(message["role"] == ("assistant" if i % 2 else "user"))
        text(message["content"], MAX_REPLY if i % 2 else 16384)


def child():
    """This process receives credentials only on the pipe and owns its network connection."""
    import resource

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    from temporary_provider import stream

    payload = decode(sys.stdin.buffer.readline(1048576))
    total = 0

    def delta(part):
        nonlocal total
        check(isinstance(part, str) and "\0" not in part)
        total += len(part.encode())
        check(total <= MAX_REPLY)
        if part:
            sys.stdout.buffer.write(encode(dict(text=part)) + b"\n")
            sys.stdout.buffer.flush()

    stream(payload["cfg"], payload["key"], payload["messages"], delta)
    sys.stdout.buffer.write(b'{"done":true}\n')
    sys.stdout.buffer.flush()


def channel(cfg, epoch):
    # A fresh process, key replacement or provider change cannot inherit a private conversation.
    return digest(encode([epoch, cfg["binding"], cfg.get("revision")]))


def respond(store, conn, request, stop, epoch):
    from agent import lines, terminate

    check(set(request) == {"action", "messages", "modelBinding"})
    messages = request["messages"]
    validate(messages, True)
    with store.tx() as db:
        cfg = models.current(db)
        check(
            cfg["executor"]
            and request["modelBinding"] == channel(cfg, epoch)
            and models.available(store, cfg)
        )
        payload = encode(dict(cfg=models.validate(cfg), key=store.models.key(cfg), messages=messages))
    here = Path(__file__).resolve()
    args = [sys.executable, "-IB", str(here)]
    if sys.platform == "linux":
        args = [sys.executable, "-IB", str(here.with_name("child.py")), str(os.getpid()), *args]
    # A half-closed request socket stays writable until its owner leaves.
    monitor = select.poll()
    monitor.register(conn, select.POLLHUP | select.POLLERR)
    beat = 0.0

    def poll():
        nonlocal beat
        check(not stop.is_set() and not monitor.poll(0), "cancelled")
        if time.monotonic() >= beat:
            conn.sendall(b"\n")
            beat = time.monotonic() + 0.5

    conn.settimeout(1)
    poll()
    proc = subprocess.Popen(
        args,
        cwd="/",
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        env={"LANG": "C.UTF-8", "PATH": "/usr/bin:/bin", "HOME": "/nonexistent"},
    )
    try:
        poll()
        proc.stdin.write(payload + b"\n")
        proc.stdin.close()
        parts = []
        total = 0
        for line in lines(proc, poll, timeout=120):
            data = decode(line)
            if data == {"done": True}:
                validate(messages + [dict(role="assistant", content="".join(parts))], False)
                conn.sendall(b'{"done":true}\n')
                return
            part = data["text"]
            total += len(part.encode())
            check(total <= MAX_REPLY)
            parts.append(part)
            conn.sendall(encode(dict(text=part)) + b"\n")
    finally:
        terminate(proc)


class Turn:
    """The GTK owner closes this socket on stop, page exit or process termination."""

    def __init__(self):
        self.cancelled = threading.Event()
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)

    def cancel(self):
        self.cancelled.set()
        with contextlib.suppress(OSError):
            self.sock.shutdown(socket.SHUT_RDWR)
        self.sock.close()

    def send(self, root, binding, messages, emit):
        from host import LOCAL

        with self.sock as conn:
            validate(messages, True)
            owner = Store(root)
            conn.settimeout(5)
            conn.connect(str(owner.root / LOCAL))
            check(not self.cancelled.is_set())
            conn.sendall(encode(dict(action="temporary", modelBinding=binding, messages=messages)))
            conn.shutdown(socket.SHUT_WR)
            with conn.makefile("rb") as incoming:
                parts = []
                total = 0
                while not self.cancelled.is_set():
                    line = incoming.readline(1048576)
                    check(line and line.endswith(b"\n"))
                    if line == b"\n":
                        continue
                    reply = decode(line)
                    if reply == {"done": True}:
                        return text("".join(parts), MAX_REPLY)
                    part = reply["text"]
                    total += len(part.encode())
                    check(total <= MAX_REPLY)
                    parts.append(part)
                    emit(part)


class Promotion:
    """Serialize the commit with navigation, after waiting for the DB outside the UI lock."""

    def __init__(self):
        self.lock = threading.Lock()
        self.active = True
        self.operation = uid()

    def discard(self):
        with self.lock:
            self.active = False

    def keep(self, root, binding, messages, draft):
        import conversation_mode as modes
        from workbench import LOCAL, tables, replay, get_task
        from tasks import save

        validate(messages, False)
        check(isinstance(draft, str) and len(draft.encode()) <= 16384 and "\0" not in draft)
        store = Store(root)
        fingerprint = digest(encode(["temporary.keep", binding, messages, draft]))
        with store.tx() as db:
            cfg = models.current(db)
            check(cfg["binding"] == binding and cfg["executor"])
            # The caller may have left while the database was locked. No writing before this check.
            with self.lock:
                check(self.active, "cancelled")
                tables(db)
                existing = replay(db, self.operation, fingerprint)
                if existing:
                    t = get_task(store, db, existing["receipt"]["task"])
                    check(modes.is_ordinary(t))
                    return t["id"]
                ids = [uid() for _ in messages[::2]]
                for i, cid in enumerate(ids):
                    t = dict(
                        id=cid,
                        run=uid(),
                        version=0,
                        project=modes.ORDINARY,
                        grant=modes.ORDINARY,
                        peer=LOCAL,
                        grantPeer=LOCAL,
                        workbench=True,
                        localOnly=True,
                        ordinary=True,
                        taskMode="chat",
                        modelBinding=binding,
                        phase="completed",
                        started=now(),
                        prompt=messages[2 * i]["content"],
                        output=messages[2 * i + 1]["content"],
                        queue=[],
                        activities=[],
                        effectLog=1,
                    )
                    if i:
                        t.update(
                            previousTask=ids[i - 1],
                            thread=ids[0],
                            threadTitle=messages[0]["content"].strip()[:96],
                        )
                    if i + 1 < len(ids):
                        t["nextTask"] = ids[i + 1]
                    save(db, t)
                if draft:
                    # Share the normal per-turn draft representation, never the home slot.
                    from workbench import _put, draft_table

                    draft_table(db)
                    _put(
                        db,
                        modes.ORDINARY,
                        ids[-1],
                        dict(
                            content=draft,
                            anchor=len(draft),
                            cursor=len(draft),
                            operationID=uid(),
                            taskMode="chat",
                            mode="enqueue",
                        ),
                    )
                db.execute(
                    "INSERT INTO local_ops VALUES(?,NULL,?,?)",
                    (self.operation, fingerprint, encode(dict(task=ids[-1]))),
                )
                db.commit()
                return ids[-1]


if __name__ == "__main__":
    try:
        child()
    except Exception:
        sys.exit(1)
