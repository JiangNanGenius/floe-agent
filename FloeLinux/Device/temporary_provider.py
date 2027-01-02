# SPDX-License-Identifier: MPL-2.0
"""One stateless FloeCoreHost turn. Provider HTTP and SSE belong to Swift."""

import contextlib
import os
import selectors
import subprocess
import sys
import time
from pathlib import Path

import models
from agent import lines
from store import Reject, check, decode, encode, uid
from temporary import MAX_REPLY, validate

_READY = dict(v=1, op="temporary", event="ready")
_IDLE = 45


@contextlib.contextmanager
def _process(engine, poll):
    launch = [str(engine), "--temporary-chat"]
    if sys.platform == "linux":
        launch = [sys.executable, "-IB", str(Path(__file__).with_name("child.py")), str(os.getpid()), *launch]
    with subprocess.Popen(
        launch, cwd="/", stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        start_new_session=True, env={"LANG": "C.UTF-8", "PATH": "/usr/bin:/bin", "HOME": "/nonexistent"},
    ) as proc:
        try:
            # Read the handshake on the same iterator. Never discard any extra output.
            expires = time.monotonic() + 5

            def tick():
                poll()
                check(time.monotonic() < expires, "timeout")

            incoming = lines(proc, tick, timeout=120, strict=True)
            ready = decode(next(incoming, b"{}"))
            check(type(ready.get("v")) is int and ready == _READY, "unavailable")
            expires = time.monotonic() + _IDLE

            def events():
                nonlocal expires
                for line in incoming:
                    tick()
                    expires = time.monotonic() + _IDLE
                    yield decode(line)

            yield proc, events(), tick
        finally:
            # This child execs the text-only host in place. Kill just this
            # owned process, then Popen.__exit__ closes both pipes and reaps.
            if proc.returncode is None:
                proc.kill()


def available(engine):
    """Probe without model data. A legacy host must never receive the payload."""
    try:
        with _process(engine, lambda: None):
            return True
    except (OSError, Reject, ValueError, RecursionError):
        return False


def stream(cfg, key, messages, emit, *, engine, poll, verify, tools=None, perform=None):
    try:
        validate(messages, True)
        check(isinstance(key, str) and len(key) <= 8192)
        check(not key or (key.isascii() and key.isprintable() and key == key.strip()))
        rid = uid()
        req = dict(v=1, op="temporary", id=rid, key=key, messages=messages, **models.validate(cfg))
        if tools:
            req["tools"] = tools
        payload = memoryview(encode(req) + b"\n")
        check(len(payload) <= 1048576, "tooLarge")
        with _process(engine, poll) as (proc, events, tick):
            # A full pipe must not prevent owner cancellation.
            verify()
            os.set_blocking(proc.stdin.fileno(), False)
            def write(payload):
                with selectors.DefaultSelector() as selector:
                    selector.register(proc.stdin, selectors.EVENT_WRITE)
                    while payload:
                        tick()
                        if selector.select(0.15):
                            payload = payload[os.write(proc.stdin.fileno(), payload[:4096]):]
            write(payload)
            if not tools:
                proc.stdin.close()
            total, done, useful = 0, False, False
            for event in events:
                check(not done and type(event.get("v")) is int and event["v"] == 1 and event["id"] == rid)
                if event["event"] == "tool":
                    check(tools and event["name"] in {x["name"] for x in tools})
                    verify()
                    result = perform(event["name"], event["arguments"])
                    verify()
                    write(memoryview(encode(dict(v=1, id=rid, op="result", callId=event["callId"],
                                                 text=result, error=False)) + b"\n"))
                elif event["event"] == "done":
                    check(set(event) == {"v", "id", "event"} and useful)
                    done = True
                else:
                    check(event["event"] == "delta" and set(event) == {"v", "id", "event", "text"})
                    part = event["text"]
                    check(isinstance(part, str) and part and "\0" not in part)
                    total += len(part.encode())
                    check(total <= MAX_REPLY, "tooLarge")
                    useful = useful or bool(part.strip())
                    emit(part)
            proc.stdin.close()
            check(done and proc.wait(timeout=1) == 0, "disconnected")
            verify()
            return
    except Reject as exc:
        reason = str(exc) if str(exc) in ("tooLarge", "timeout", "disconnected", "cancelled") else "providerFailure"
    except Exception:
        reason = "providerFailure"
    # Never retain transport exceptions or include a provider response in errors.
    raise Reject(reason)
