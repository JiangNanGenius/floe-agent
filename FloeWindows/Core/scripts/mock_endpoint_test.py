#!/usr/bin/env python3
"""Offline end-to-end test for FloeCoreHost against a loopback mock provider.

Spins an HTTP server on 127.0.0.1 that speaks all three wire protocols
(OpenAI Chat Completions, OpenAI Responses, Anthropic Messages) with real
SSE streaming and a scripted tool call, launches the FloeCoreHost binary,
drives the v1 JSONL protocol over stdin/stdout and asserts the exact event
sequence. No network beyond loopback; no external accounts; no secrets.

Usage:
    python3 scripts/mock_endpoint_test.py /path/to/FloeCoreHost[.exe]

Environment:
    FLOE_HOST_BIN   alternative way to supply the binary path.
    FLOE_KEEP_MOCK_LOG=1  keep the captured stdout/stdin transcript.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODEL = "mock-model"
API_KEY = "sk-mock-not-a-real-secret"
EXPECTED_COMMAND = "echo hello"


# ---------------------------------------------------------------------------
# Scripted model behaviour: one tool call, then a final answer. The arguments
# and expected result are fixed so the test can assert exact wire events.

WIRE_TOOL_NAME = "exec.shell"  # canonical dotted name (custom profile)


def chat_completion_events() -> list[bytes]:
    call_id = "call_mock_1"
    args = json.dumps({"command": EXPECTED_COMMAND})
    chunks = [
        {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "created": 1,
         "model": MODEL, "choices": [{"index": 0, "delta": {"role": "assistant", "content": ""},
                                       "finish_reason": None}]},
    ]
    # Split the tool-call JSON across chunks to prove real streaming assembly.
    half = len(args) // 2
    tool_deltas = [
        {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "created": 1,
         "model": MODEL,
         "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": call_id,
            "type": "function", "function": {"name": WIRE_TOOL_NAME, "arguments": args[:half]}}]},
            "finish_reason": None}]},
        {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "created": 1,
         "model": MODEL,
         "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0,
            "function": {"arguments": args[half:]}}]}, "finish_reason": None}]},
        {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "created": 1,
         "model": MODEL,
         "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
    ]
    return [f"data: {json.dumps(c)}\n\n".encode() for c in chunks + tool_deltas]


def chat_completion_final() -> list[bytes]:
    chunks = [
        {"id": "chatcmpl-mock2", "object": "chat.completion.chunk", "created": 2,
         "model": MODEL, "choices": [{"index": 0, "delta": {"content": "done:"}, "finish_reason": None}]},
        {"id": "chatcmpl-mock2", "object": "chat.completion.chunk", "created": 2,
         "model": MODEL, "choices": [{"index": 0, "delta": {"content": "ok"}, "finish_reason": None}]},
        {"id": "chatcmpl-mock2", "object": "chat.completion.chunk", "created": 2,
         "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
    ]
    return [f"data: {json.dumps(c)}\n\n".encode() for c in chunks]


def responses_events() -> list[bytes]:
    call_id = "call_mock_1"
    args = json.dumps({"command": EXPECTED_COMMAND})
    events = [
        {"type": "response.output_item.done", "item": {"type": "function_call",
         "call_id": call_id, "name": WIRE_TOOL_NAME, "arguments": args}},
        {"type": "response.completed",
         "response": {"id": "resp-mock", "status": "completed",
                      "output": [{"type": "function_call", "call_id": call_id,
                                  "name": WIRE_TOOL_NAME, "arguments": args}]}},
    ]
    return [f"data: {json.dumps(e)}\n\n".encode() for e in events]


def responses_final() -> list[bytes]:
    events = [
        {"type": "response.output_text.delta", "delta": "done:ok"},
        {"type": "response.completed", "response": {"id": "resp-mock2",
         "status": "completed", "output": []}},
    ]
    return [f"data: {json.dumps(e)}\n\n".encode() for e in events]


def anthropic_events() -> list[bytes]:
    call_id = "call_mock_1"
    args = json.dumps({"command": EXPECTED_COMMAND})
    events = [
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "tool_use", "id": call_id, "name": WIRE_TOOL_NAME,
                           "input": {}}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "input_json_delta", "partial_json": args}},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
        {"type": "message_stop"},
    ]
    return [f"data: {json.dumps(e)}\n\n".encode() for e in events]


def anthropic_final() -> list[bytes]:
    events = [
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "text", "text": ""}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "text_delta", "text": "done:ok"}},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"}},
        {"type": "message_stop"},
    ]
    return [f"data: {json.dumps(e)}\n\n".encode() for e in events]


class MockHandler(BaseHTTPRequestHandler):
    request_count = 0
    lock = threading.Lock()

    def log_message(self, *args):  # keep stderr clean
        pass

    provider = ""
    expected_path = ""
    keyless = False

    def _auth_ok(self) -> bool:
        anthropic = self.provider == "anthropic"
        return (self.headers.get_all("Authorization", []) ==
                ([] if self.keyless or anthropic else [f"Bearer {API_KEY}"]) and
                self.headers.get_all("x-api-key", []) ==
                ([] if self.keyless or not anthropic else [API_KEY]) and
                self.headers.get_all("anthropic-version", []) ==
                (["2023-06-01"] if anthropic else []))

    def _sse(self, events: list[bytes]):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        for event in events:
            self.wfile.write(event)
            self.wfile.flush()
            time.sleep(0.02)
        self.wfile.write(b"data: [DONE]\n\n")

    def do_POST(self):  # noqa: N802
        if not self._auth_ok():
            body = json.dumps({"error": {"message": "bad key"}}).encode()
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        length = int(self.headers.get("Content-Length", "0"))
        try:
            payload = json.loads(self.rfile.read(length))
        except Exception:
            payload = {}
        with MockHandler.lock:
            MockHandler.request_count += 1
            count = MockHandler.request_count
        stream = bool(payload.get("stream"))
        assert stream, "host must request streaming"

        assert self.path == self.expected_path and count <= 2, "unexpected route or retry"
        assert payload.get("model") == MODEL
        if self.provider == "chat":
            assert "max_tokens" not in payload and "max_completion_tokens" not in payload
            assert payload.get("stream_options", {}).get("include_usage") is True
            self._sse(chat_completion_events() if count % 2 == 1 else chat_completion_final())
        elif self.provider == "responses":
            assert "max_output_tokens" not in payload
            self._sse(responses_events() if count % 2 == 1 else responses_final())
        elif self.provider == "anthropic":
            assert payload.get("max_tokens") == 8192
            self._sse(anthropic_events() if count % 2 == 1 else anthropic_final())
        else:
            self.send_response(404)
            self.end_headers()


def wait_for_line(pipe, timeout: float = 30.0):
    """Read one JSONL event from the host with a deadline."""
    deadline = time.time() + timeout
    buffer = b""
    while time.time() < deadline:
        chunk = pipe.read(1)
        if not chunk:
            raise RuntimeError("host stdout closed unexpectedly")
        if chunk == b"\n":
            return json.loads(buffer.decode("utf-8"))
        buffer += chunk
    raise TimeoutError(f"timed out waiting for an event; partial={buffer!r}")


def check_limits(host_bin: str, port: int, workdir: str) -> None:
    for window, output in [(128, 129), (128, 32)]:
        start = {
            "v": 1, "op": "start", "id": "limits", "baseUrl": f"http://127.0.0.1:{port}",
            "key": "", "model": MODEL, "provider": "chat", "mode": "agent",
            "contextTokens": window, "maxOutputTokens": output,
            "messages": [{"role": "user", "content": "上下文" * 500}], "tools": [],
            "db": os.path.join(workdir, "limits.db"), "conversationId": str(uuid.uuid4())
        }
        before = MockHandler.request_count
        with subprocess.Popen([host_bin], cwd=workdir, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            deadline = threading.Timer(30, proc.kill)
            deadline.start()
            try:
                proc.stdin.write((json.dumps(start) + "\n").encode())
                proc.stdin.flush()
                first = wait_for_line(proc.stdout)
                assert first["event"] == "error", first
                assert any(t in first["text"] for t in ("Invalid model token limits", "Context full", "上下文已满")), first
                assert MockHandler.request_count == before
            finally:
                proc.stdin.close()
                proc.wait(timeout=10)
                deadline.cancel()
    print("PASS invalid output and oversized input rejected before dispatch")


def run_case(host_bin: str, provider: str, port: int, workdir: str, keyless: bool = False) -> None:
    prefix = "/proxy/v1" if keyless else ""
    route = {"chat": "/chat/completions", "responses": "/responses",
             "anthropic": "/messages" if keyless else "/v1/messages"}[provider]
    db_path = os.path.join(workdir, f"engine-{provider}.db")
    conversation_id = str(uuid.uuid4())
    start_op = {
        "v": 1, "op": "start", "id": f"run-{provider}",
        "baseUrl": f"http://127.0.0.1:{port}{prefix}",
        "key": "" if keyless else API_KEY, "model": MODEL, "provider": provider, "mode": "agent",
        "messages": [{"role": "user", "content": "run the command"}],
        "tools": [{"name": "exec.shell", "description": "Run a shell command",
                   "parameters": {"type": "object",
                                  "properties": {"command": {"type": "string"}},
                                  "required": ["command"]}}],
        "db": db_path, "conversationId": conversation_id,
    }
    with MockHandler.lock:
        MockHandler.request_count = 0
        MockHandler.provider = provider
        MockHandler.expected_path = prefix + route
        MockHandler.keyless = keyless
    proc = subprocess.Popen(
        [host_bin], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, cwd=workdir)

    deadline = threading.Timer(75, proc.kill)
    deadline.start()
    transcript = []
    try:
        proc.stdin.write((json.dumps(start_op) + "\n").encode())
        proc.stdin.flush()

        tool_seen = False
        call_id = None
        while True:
            event = wait_for_line(proc.stdout)
            transcript.append(event)
            assert event.get("v") == 1, event
            kind = event.get("event")
            if kind == "delta":
                assert "text" in event, event
            elif kind == "tool":
                tool_seen = True
                call_id = event["callId"]
                assert event["name"] == "exec.shell", event  # canonical dotted name
                assert event["arguments"]["command"] == EXPECTED_COMMAND, event
                result_op = {"v": 1, "op": "result", "id": event["id"],
                             "callId": call_id, "text": "hello\n", "error": False}
                proc.stdin.write((json.dumps(result_op) + "\n").encode())
                proc.stdin.flush()
            elif kind in ("done", "error", "cancelled"):
                assert kind == "done", f"unexpected terminal event: {event}"
                break
            else:
                raise AssertionError(f"unexpected event: {event}")
        assert tool_seen, f"no tool event in transcript: {transcript}"
        assert MockHandler.request_count == 2, "expected a tool round and a final round"
        if not os.path.exists(db_path):
            raise AssertionError(f"engine DB was not created: {db_path}")
    finally:
        deadline.cancel()
        proc.stdin.close()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
        stderr = proc.stderr.read().decode("utf-8", "replace")
        if os.environ.get("FLOE_KEEP_MOCK_LOG"):
            print(f"--- transcript ({provider}) ---")
            for event in transcript:
                print(json.dumps(event))
            print(f"--- host stderr ({provider}) ---\n{stderr}")
        assert API_KEY not in stderr, "stderr must never carry the API key"
    label = f"{provider} keyless gateway" if keyless else provider
    print(f"PASS {label}: {len(transcript)} events, terminal={transcript[-1]['event']}")


def check_windows_timer_lease(host_bin: str, workdir: str) -> None:
    """Exercise the installed host with two owners in one disposable profile."""
    from pathlib import Path

    if not __debug__:
        raise RuntimeError("Timer checks require Python assertions")
    directory = Path(workdir) / "Timekeeping"
    directory.mkdir(mode=0o700)
    state = directory / "state.json"
    command = [host_bin, "--timekeeping"]
    ready = {"v": 1, "op": "timekeeping", "event": "ready"}

    def read_once():
        child = subprocess.run(command, input=b'{"op":"read"}\n', cwd=workdir,
                               stdout=subprocess.PIPE, check=True, timeout=15)
        handshake, result = map(json.loads, child.stdout.splitlines())
        assert handshake == ready
        return result

    with subprocess.Popen(command, cwd=workdir, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as owner:
        deadline = threading.Timer(30, owner.kill)
        deadline.start()
        try:
            assert wait_for_line(owner.stdout) == ready
            owner.stdin.write(b'{"op":"read"}\n')
            owner.stdin.flush()
            assert wait_for_line(owner.stdout)["archive"]["revision"] == 0
            owner.stdin.write(b'{"op":"add","revision":0,"label":"test","duration":60}\n')
            owner.stdin.flush()
            archive = wait_for_line(owner.stdout)["archive"]
            assert archive["revision"] == 1 and len(archive["timers"]) == 1
            saved = state.read_bytes()
            assert read_once() == {"error": "busy"}
            assert state.read_bytes() == saved
            owner.stdin.close()
            assert owner.wait(timeout=10) == 0
        finally:
            deadline.cancel()
            if owner.poll() is None:
                owner.kill()
    reopened = read_once()["archive"]
    assert reopened["revision"] == 1 and len(reopened["timers"]) == 1
    assert reopened["timers"][0]["id"] == archive["timers"][0]["id"]
    assert reopened["timers"][0]["label"] == "test"
    assert state.read_bytes() == saved
    print("PASS timer lease: save, reject second owner, reopen")


def main() -> int:
    host_bin = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("FLOE_HOST_BIN")
    if not host_bin:
        print(__doc__)
        return 2
    host_bin = os.path.abspath(host_bin)
    if not os.path.isfile(host_bin):
        print(f"host binary not found: {host_bin}")
        return 2

    server = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    import tempfile
    failures = 0
    with tempfile.TemporaryDirectory(prefix="floe-limits-") as workdir:
        check_limits(host_bin, port, workdir)
    for provider in ("chat", "responses", "anthropic"):
        try:
            with tempfile.TemporaryDirectory(prefix="floe-mock-") as workdir:
                run_case(host_bin, provider, port, workdir)
            with tempfile.TemporaryDirectory(prefix="floe-keyless-") as workdir:
                run_case(host_bin, provider, port, workdir, keyless=True)
        except Exception as exc:  # report and continue with other protocols
            print(f"FAIL {provider}: {exc}")
            failures += 1
    server.shutdown()
    if os.name == "nt":
        with tempfile.TemporaryDirectory(prefix="floe-timer-") as workdir:
            check_windows_timer_lease(host_bin, workdir)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
