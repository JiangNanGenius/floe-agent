#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run against a staged Linux bundle. The provider and private service use loopback only."""

import os
import runpy
import subprocess
import sys
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

flow = runpy.run_path(str(Path(__file__).with_name("test-flow.py")))
from host import query
import temporary
from store import Store, Reject, encode, decode, uid
from workbench import draft, api


class Provider(BaseHTTPRequestHandler):
    requests = []
    started = threading.Event()
    closed = threading.Event()

    def log_message(self, *args):
        pass

    def do_POST(self):
        req = decode(self.rfile.read(int(self.headers["Content-Length"])))
        self.requests.append(req)
        assert not req.get("tools")
        last = req["messages"][-1]["content"]
        if last.startswith("slow"):
            self.started.set()
            self.connection.settimeout(6)
            if not self.connection.recv(1):
                self.closed.set()
            return
        if last.startswith("drop"):
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, reason in (
            (dict(role="assistant", content=""), None),
            (dict(content="reply"), None),
            ({}, "stop"),
        ):
            chunk = dict(
                id="test",
                object="chat.completion.chunk",
                created=1,
                model="demo",
                choices=[dict(index=0, delta=delta, finish_reason=reason)],
            )
            self.wfile.write(b"data: " + encode(chunk) + b"\n\n")
        if last.startswith("cut"):
            return
        self.wfile.write(b"data: [DONE]\n\n")


def reject(fn):
    try:
        fn()
    except (OSError, Reject, ValueError):
        return
    raise AssertionError("Expected rejection")


def message(content):
    return dict(role="user", content=content)


def run():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Provider))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        host = flow["Client"](root / "state", server, stack, True)
        store = Store(host.root)
        local = query(store, action="desktop")
        assert local["temporaryChat"] and local["ordinaryTasks"] and not local["projects"]
        binding = local["modelBinding"]
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=2))
        marker = uid()

        def send(turn, script, model=local["temporaryBinding"]):
            received = []
            answer = turn.send(host.root, model, script, received.append)
            assert answer == "".join(received) == "reply"
            return answer

        def clean():
            assert not query(store, action="desktop")["tasks"]
            assert not api(store, "GET", "/api/state", {})["tasks"]
            for file in root.rglob("*"):
                if file.is_file():
                    assert marker.encode() not in file.read_bytes()

        first = [message(marker)]
        reject(lambda: send(temporary.Turn(), first, "wrong"))
        reject(lambda: send(temporary.Turn(), [dict(role="system", content="test")]))
        reject(lambda: send(temporary.Turn(), [message("x" * 16385)]))
        reject(lambda: query(store, action="temporary", messages=first, projectID=None, modelBinding=binding))
        assert not Provider.requests
        answer = send(temporary.Turn(), first)
        turns = first + [dict(role="assistant", content=answer), message("second")]
        answer = send(temporary.Turn(), turns)
        assert Provider.requests[-1]["messages"][-3:] == turns
        turns.append(dict(role="assistant", content=answer))
        reject(lambda: send(temporary.Turn(), [message("drop" + marker)]))
        reject(lambda: send(temporary.Turn(), [message("cut" + marker)]))
        assert len(Provider.requests) == 4
        clean()
        print("PASS memory only, no tools, no retries, no project, binding, input bounds", flush=True)

        slow = temporary.Turn()
        pending = pool.submit(send, slow, [message("slow" + marker)])
        assert Provider.started.wait(5)
        clean()
        slow.cancel()
        assert Provider.closed.wait(4)
        reject(lambda: pending.result(timeout=5))
        Provider.started.clear()
        Provider.closed.clear()

        # Abrupt frontend process death must close the single-use provider connection.
        child = """import sys
sys.path.insert(0,sys.argv[1])
import temporary,host
from store import Store
binding=host.query(Store(sys.argv[2]),action="desktop")["temporaryBinding"]
temporary.Turn().send(sys.argv[2],binding,[{"role":"user","content":"slow-exit"}],lambda part:None)
"""
        with subprocess.Popen(
            [sys.executable, "-IB", "-c", child, str(flow["BASE"] / "Device"), str(host.root)]
        ) as proc:
            try:
                assert Provider.started.wait(6)
            finally:
                proc.kill()
        assert Provider.closed.wait(4)
        count = len(Provider.requests)
        host.shutdown()
        host.start()
        clean()
        reject(lambda: send(temporary.Turn(), first))
        assert len(Provider.requests) == count
        print("PASS stop, window process death, provider socket closure and no restart replay", flush=True)

        saved = draft(store, None, None)
        saved = draft(store, None, None, dict(saved, content="home", operationID=uid()))
        fence = temporary.Promotion()
        with store.tx():
            pending = pool.submit(fence.keep, host.root, binding, turns, "")
            fence.discard()
        reject(lambda: pending.result(timeout=5))
        reject(lambda: temporary.Promotion().keep(host.root, "different", turns, ""))
        clean()
        print("PASS discarded pending Keep and mismatched model leave no history", flush=True)
        keep = temporary.Promotion()
        cid = keep.keep(host.root, binding, turns, "unsent")
        assert cid == keep.keep(host.root, binding, turns, "unsent")
        reject(lambda: keep.keep(host.root, binding, turns, "changed"))
        host.shutdown()
        host.start()
        state = query(store, action="desktop")
        assert len(state["tasks"]) == 1 and not state["projects"]
        item = query(store, action="compose", mode="read", task=cid, projectID=None)
        assert item["taskMode"] == "chat" and item["follow"] and item["previousTask"]
        assert item["prompt"] == "second" and item["answer"] == answer
        assert item["history"][0]["prompt"] == marker
        assert not api(store, "GET", "/api/state", {})["tasks"]
        reject(lambda: api(store, "GET", "/api/tasks/" + cid, {}))
        assert draft(store, None, cid)["content"] == "unsent" and draft(store, None, None) == saved
        assert len(Provider.requests) == count
        print(
            "PASS explicit atomic Keep, receipt, home draft intact, continuation ready and browser denied",
            flush=True,
        )


if __name__ == "__main__":
    os.umask(0o077)
    run()
