#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the built CLI in isolated roots against a loopback SSE fixture."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

binary = str(Path(sys.argv[1]).resolve())
token = secrets.token_hex(24)
env = dict(os.environ, FLOE_API_KEY=token, NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
requests = []
interrupt_started = threading.Event()


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append((self.path, body))
        assert body["stream"] is True
        if self.path == "/anthropic":
            assert self.headers["x-api-key"] == token
        else:
            assert self.headers["Authorization"] == "Bearer " + token
        if self.path == "/redirect":
            self.send_response(307)
            self.send_header("Location", "/other")
            self.end_headers()
            return
        if self.path == "/error":
            self.send_error(401, token)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        if self.path == "/interrupt":
            interrupt_started.set()
        if self.path in ("/stall", "/interrupt"):
            time.sleep(4)
            return
        if self.path == "/anthropic":
            frames = [{"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}},
                      {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}},
                      {"type": "message_stop"}]
        else:
            frames = [{"choices": [{"index": 0, "delta": {"content": "你"}}]}]
            if self.path != "/truncated":
                frames += [{"choices": [{"index": 0, "delta": {"content": "好"}, "finish_reason": "stop"}]}, "[DONE]"]
        for event in frames:
            frame = event if isinstance(event, str) else json.dumps(event, ensure_ascii=False)
            data = ("data: " + frame + "\r\n\r\n").encode()
            for chunk in (data[:-5], data[-5:]):
                self.wfile.write(chunk)
                self.wfile.flush()


def invoke(*args, code=0, stdin=None, raw=False):
    result = subprocess.run([binary, *args], input=stdin, capture_output=True, timeout=12, env=env)
    assert token.encode() not in result.stdout + result.stderr
    assert result.returncode == code, (args, result.returncode, result.stdout[:500], result.stderr[:500])
    if raw or not result.stdout:
        return result.stdout
    return json.loads(result.stdout)


def check(base, url):
    state, workspace = base / "state", base / "workspace"
    workspace.mkdir()
    (workspace / "sample").write_text("abc")
    flags = ["--mode", "execution", "--state-root", str(state)]
    scope = [*flags, "--workspace", str(workspace), "--owner", "cli-test"]
    run = ["task", "run", *scope]
    chat = ["chat", *scope, "--model", "demo", "--endpoint", url + "/chat"]
    assert invoke("probe", "--mode", "bridge")["capabilities"] == ["probe", "bridge.digest"]
    assert "task.run" in invoke("probe", "--mode", "execution")["capabilities"]
    invoke("bridge", "digest", "--mode", "bridge", "--input", str(workspace), "--state-root", str(state), code=2)
    invoke("task", "run", "--mode", "bridge", "--summary", code=3)
    assert not state.exists()
    invoke("task", "init", *flags)
    assert state.stat().st_mode & 0o777 == 0o700
    invoke(*run, "--summary", "--command", "true", code=2)
    invoke(*run, "--summary", "--max-depth", "-1", code=2)
    invoke(*run, "--summary", "--output", "../outside", code=2)
    invoke(*run, "--command", "true", "--bogus", "yes", code=2)
    invoke(*run, "--command", "true", "--owner", "other", code=2)
    assert invoke("task", "list", *flags) == []
    assert invoke("bridge", "digest", "--mode", "bridge", "--input", str(workspace))["entries"] == 1
    (workspace / "link").symlink_to(state)
    invoke("bridge", "digest", "--mode", "bridge", "--input", str(workspace), code=2)
    summary = invoke(*run, "--summary", "--output", "report.json")
    body = invoke("task", "results", *flags, "--run", summary["run"]["runID"], "--body")
    assert not body["isComplete"] and body["fileCount"] == 1
    assert json.loads((workspace / "report.json").read_text()) == body
    print("PASS modes, validation, summary, digest and committed output", flush=True)

    receipt = invoke(*run, "--command", "-", stdin=b'test -z "$FLOE_API_KEY" && printf "%s" "$FLOE_RUN_ID"; printf err >&2')
    rid = receipt["run"]["runID"]
    assert invoke("task", "wait", *flags, "--run", rid)["envelope"]["conclusion"] == "completed"
    logs = ["task", "logs", *flags, "--run", rid]
    assert invoke(*logs, raw=True) == rid.encode()
    assert invoke(*logs, "--stderr", raw=True) == b"err"
    (state / "runs" / rid / "stdout").write_bytes(b"altered")
    invoke(*logs, code=5)
    failed = invoke(*run, "--command", "echo error >&2; exit 9", code=8)
    assert invoke("task", "logs", *flags, "--run", failed["run"]["runID"], "--stderr", raw=True) == b"error\n"
    large = invoke(*run, "--command", "head -c 1048576 /dev/zero")
    assert invoke("task", "results", *flags, "--run", large["run"]["runID"], "--body")["stdoutSHA256"] == hashlib.sha256(bytes(1048576)).hexdigest()
    invoke(*run, "--command", "head -c 16777217 /dev/zero", code=8)
    start = time.monotonic()
    invoke(*run, "--timeout", "1", "--command", "(trap '' TERM; sleep 30) & wait", code=124)
    assert time.monotonic() - start < 6
    print("PASS shell captures, environment, tamper, output limit and group timeout", flush=True)

    for interrupt in (False, True):
        with subprocess.Popen([binary, *run, "--command", "sleep 30 & wait"], stdout=subprocess.PIPE, env=env) as child:
            for _ in range(100):
                status = invoke("task", "status", *flags)
                if status["state"] == "running":
                    break
                time.sleep(.03)
            assert status["state"] == "running"
            ref = status["tail"]["run"]
            selector = [*flags, "--run", ref["runID"]]
            invoke(*run, "--summary", code=7)
            if not interrupt:
                invoke("task", "wait", *selector, "--timeout", "1", code=124)
                assert invoke("task", "status", *flags)["state"] == "running"
            with subprocess.Popen([binary, "task", "events", *selector, "--follow", "--after", str(status["tail"]["sequence"])],
                                  stdout=subprocess.PIPE, env=env) as watcher:
                if interrupt:
                    child.send_signal(signal.SIGINT)
                else:
                    invoke("task", "cancel", *selector, "--lease", ref["runID"], code=11)
                    invoke("task", "cancel", *selector, "--lease", ref["leaseID"])
                assert json.loads(child.communicate(timeout=6)[0])["conclusion"] == "cancelled"
                assert child.returncode == 130
                events = [json.loads(line) for line in watcher.communicate(timeout=6)[0].splitlines()]
                assert watcher.returncode == 0 and events[-1]["phase"] == "run.cancelled"
                assert all(e["sequence"] > status["tail"]["sequence"] for e in events)
    print("PASS lease exclusion, events, cross-process cancellation and SIGINT", flush=True)

    schedule = ["--schedule", str(uuid.uuid4()), "--at", "2026-01-01T12:00:00Z", "--cadence", "once"]
    expected = invoke("task", "schedule", *flags, *schedule)
    job = [*run, *schedule, "--command", "echo scheduled >> count"]
    assert invoke(*job)["run"]["runID"] == expected["occurrenceID"]
    assert invoke(*job)["skipped"] == "already claimed"
    assert (workspace / "count").read_text() == "scheduled\n"
    invoke(*run, *schedule, "--summary", code=2)
    schedule[1] = str(uuid.uuid4())
    schedule[3] = "2099-01-01T12:00:00Z"
    assert "occurrenceID" not in invoke(*run, *schedule, "--command", "touch early")
    assert not (workspace / "early").exists()
    schedule[3] = "2026-01-01T12:00:00Z"
    for cadence in ("daily", "weekly", "interval"):
        schedule[-1] = cadence
        extra = ["--interval", "60"] if cadence == "interval" else ["--timezone", "Asia/Shanghai"]
        plan = invoke("task", "schedule", *flags, *schedule, *extra)
        assert plan["nextFireTime"] > plan["fireTime"]
    invoke("task", "schedule", *flags, *schedule, code=2)
    print("PASS schedule preview, coalescing, not-due and duplicate wake-ups", flush=True)

    frames = [json.loads(line) for line in invoke(*chat, "--stream", "--prompt", "-", stdin=b"hello", raw=True).splitlines()]
    assert frames[:-1] == [{"delta": "你"}, {"delta": "好"}] and frames[-1]["reply"] == "你好"
    first = frames[-1]["receipt"]["run"]
    second = invoke(*chat, "--resume", first["runID"], "--prompt", "next")["receipt"]["run"]
    assert first["taskID"] == second["taskID"] and first["runID"] != second["runID"]
    assert [m["content"] for m in requests[-1][1]["messages"]] == ["hello", "你好", "next"]
    assert len(invoke("task", "list", *flags, "--task", first["taskID"])) == 2
    assert len(invoke("task", "list", *flags, "--workload", "chat", "--limit", "1")) == 1
    invoke(*chat[:-1], url + "/other", "--resume", first["runID"], "--prompt", "no", code=2)
    invoke(*chat[:-1], "http://example.org/test", "--prompt", "no", code=2)
    assert len(requests) == 2
    repl = invoke(*chat, "--interactive", stdin=b"one\ntwo\n/history\n/new\nthree\n/quit\n", raw=True)
    assert repl.count("你好".encode()) == 3 and repl.count(b"completed") == 3
    assert [len(body["messages"]) for _, body in requests[-3:]] == [1, 3, 1]
    assert invoke(*chat[:-1], url + "/anthropic", "--api", "anthropic", "--prompt", "hello")["reply"] == "ok"
    for path in ["/truncated", "/error", "/redirect"]:
        result = invoke(*chat[:-1], url + path, "--prompt", "test", code=8)
        assert result["receipt"]["conclusion"] == "failed" and "reply" not in result
    assert not any(path == "/other" for path, _ in requests)
    invoke(*chat[:-1], url + "/stall", "--timeout", "1", "--prompt", "test", code=124)
    assert all(token.encode() not in file.read_bytes() for file in state.rglob("*") if file.is_file())
    print("PASS streamed chat, both APIs, resume, redirect refusal, truncation, HTTP error and timeout", flush=True)

    if sys.platform == "linux" and os.geteuid() != 0:
        runner = Path(binary).parent / "Scripts/model-smoke-once.py"
        if not runner.is_file():
            runner = Path(__file__).with_name("model-smoke-once.py")
        before = set(Path("/dev/shm").glob("floe-once-*"))
        for path, expected in [("/chat", 0), ("/error", 8), ("/stall", 124)]:
            check_env = {k: v for k, v in env.items() if k != "FLOE_API_KEY"}
            check_run = subprocess.run([sys.executable, str(runner), binary, "--endpoint", url + path,
                                        "--model", "demo", "--timeout", "1"],
                                       input=token.encode() + b"\n", capture_output=True, timeout=15, env=check_env)
            assert check_run.returncode == expected, (path, check_run.returncode)
            assert token.encode() not in check_run.stdout + check_run.stderr
            assert b"temporary state removed" in check_run.stdout
            assert set(Path("/dev/shm").glob("floe-once-*")) == before
        with subprocess.Popen([sys.executable, str(runner), binary, "--endpoint", url + "/interrupt",
                               "--model", "demo"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=check_env) as once:
            once.stdin.write(token.encode() + b"\n")
            once.stdin.flush()
            assert interrupt_started.wait(5)
            once.terminate()
            out, err = once.communicate(timeout=5)
            assert once.returncode == 124 and token.encode() not in out + err
            assert b"temporary state removed" in out
            assert set(Path("/dev/shm").glob("floe-once-*")) == before
        print("PASS one-shot credential cleanup on success, HTTP error, timeout and SIGTERM", flush=True)


with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        check(Path(root), "http://127.0.0.1:" + str(server.server_port))
    finally:
        server.shutdown()
