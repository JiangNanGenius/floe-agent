#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run with an actual FloeCoreHost executable. Never emit arbitrary wire content."""

import json, queue, subprocess, sys, threading, uuid

with subprocess.Popen([sys.argv[1]], stdin=-1, stdout=-1, stderr=-1) as p:
    try:
        received = queue.Queue()

        def drain():
            for line in p.stdout:
                received.put(line)

        threading.Thread(target=drain, daemon=True).start()
        marker = uuid.uuid4().hex.encode()
        for part in (b"\nmalformed-" + marker[:8], marker[8:] + b"\n{}\n"):
            p.stdin.write(part)
            p.stdin.flush()
        for _ in range(2):
            data = received.get(timeout=4)
            assert marker not in data
            reply = json.loads(data)
            assert reply == dict(id="", text="malformed operation", v=1, event="error")
        assert p.poll() is None
        print("PASS two responses before EOF, blank and split lines, no input reflected")
        p.stdin.close()
        assert p.wait(timeout=5) == 0
        diag = p.stderr.read()
        assert marker not in diag and b"stdin closed" in diag
        assert received.empty()
        print("PASS clean EOF")
    finally:
        if p.poll() is None:
            p.kill()

# Keep the provider blocked while closing only the pipe writer. No desktop
# process, process-group handling or platform-specific parent-death signal.
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import tempfile
import time


class Reply(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        size = int(self.headers["Content-Length"])
        assert 0 < size <= 524288
        data = json.loads(self.rfile.read(size))
        assert self.path == "/v1/chat/completions" and data["stream"]
        self.server.posts += 1
        self.server.seen.set()
        if not self.server.release.wait(12):
            return
        if self.server.hold:
            return
        delta = {"content": "ok"}
        finish = "stop"
        if self.server.tool:
            delta = {"tool_calls": [{"id": "q", "index": 0, "type": "function",
                      "function": {"name": "user.ask", "arguments": '{"question":"Which?"}'}}]}
            finish = "tool_calls"
        body = b""
        for change, reason in [(delta, None), ({}, finish)]:
            chunk = dict(id="chatcmpl-1", model="fixture", created=1, object="chat.completion.chunk",
                         choices=[dict(index=0, delta=change, finish_reason=reason)])
            body += b"data: " + json.dumps(chunk).encode() + b"\n\n"
        body += b"data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def active_eof(host, mode):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Reply) as server:
        server.seen, server.release = threading.Event(), threading.Event()
        server.posts = 0
        server.tool = mode == "tool"
        server.hold = mode == "blocked"
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        rid = str(uuid.uuid4())
        start = dict(v=1, op="start", id=rid, model="fixture", provider="chat", mode="chat",
                     baseUrl=f"http://127.0.0.1:{server.server_port}/v1", key="",
                     db=os.path.join(tmp, "test.db"), conversationId=str(uuid.uuid4()),
                     messages=[dict(role="user", content="run")],
                     tools=[dict(name="user.ask", description="Ask", parameters={"type": "object"})])
        env = dict(os.environ, HOME=tmp, TMPDIR=tmp, NO_PROXY="*")
        with subprocess.Popen([host], cwd=tmp, stdin=-1, stdout=-1, stderr=-1, env=env, close_fds=True) as child:
            try:
                child.stdin.write(json.dumps(start).encode() + b"\n")
                child.stdin.flush()
                assert server.seen.wait(8) and child.poll() is None
                if server.tool:
                    server.release.set()
                    q = queue.Queue()
                    threading.Thread(target=lambda: q.put(child.stdout.readline()), daemon=True).start()
                    event = json.loads(q.get(timeout=6))
                    assert event["event"] == "tool" and event["name"] == "user.ask" and event["id"] == rid
                assert child.poll() is None
                then = time.monotonic()
                child.stdin.close()
                if mode == "finish":
                    server.release.set()
                code = child.wait(timeout=3)
                elapsed = time.monotonic() - then
                assert code == 0 and server.posts == 1 and b"stdin closed" in child.stderr.read()
                replies = [json.loads(line) for line in child.stdout]
                if mode == "finish":
                    assert [e["event"] for e in replies].count("done") == 1
                    assert replies[-1]["event"] == "done" and all(e["id"] == rid for e in replies)
                    assert "".join(e.get("text", "") for e in replies if e["event"] == "delta") == "ok"
                else:
                    assert not replies and elapsed >= .4
                print(f"PASS EOF {mode} posts=1 elapsed={elapsed:.3f}s")
            finally:
                timed_out = child.poll() is None
                server.release.set()
                if timed_out:
                    print(f"FAIL {mode} still active before fixture cleanup", flush=True)
                    try:
                        child.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        print("FAIL fixture child required explicit cleanup", flush=True)
                        child.kill()
                        child.wait()
                server.shutdown()
                thread.join()


def lost_reader(host):
    with subprocess.Popen([host], stdin=-1, stdout=-1, stderr=-1) as child:
        try:
            child.stdout.close()
            child.stdin.write(b"{}\n")
            child.stdin.close()
            code = child.wait(timeout=3)
            diag = child.stderr.read()
            assert code == 1 and b"NSException" not in diag and b"Fatal error" not in diag
            print("PASS closed reader reported as controlled I/O failure")
        finally:
            if child.poll() is None:
                child.kill()


host = os.path.abspath(sys.argv[1])
for mode in ("finish", "blocked", "tool"):
    active_eof(host, mode)
lost_reader(host)
