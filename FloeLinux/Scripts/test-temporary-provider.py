#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic loopback only. Do not print HTTP requests, replies or captured child pipes."""

import contextlib
import io
import os
import secrets
import socket
import tempfile
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

DEVICE = Path(__file__).resolve().parents[1] / "Device"
sys.path.insert(0, str(DEVICE))
import temporary_provider as provider
from store import Reject, decode, encode

ENGINE = Path(os.environ.get("FLOE_TEST_CORE_HOST", DEVICE.parent / "FloeCoreHost")).resolve()


def stream(cfg, key, messages, emit, poll=lambda: None):
    return provider.stream(cfg, key, messages, emit, engine=ENGINE, poll=poll, verify=lambda: None)


KEY = secrets.token_hex(24)
SECRET = secrets.token_hex(24)
DIALOG = [{"role": r, "content": SECRET + str(i)} for i, r in enumerate(("user", "assistant", "user"))]
DONE = b"data: [DONE]\n\n"


def event(data, kind=None):
    prefix = b"event: " + kind.encode() + b"\r\n" if kind else b""
    return prefix + b"data: " + encode(data) + b"\r\n\r\n"


def chat(content="", reason=None, **extra):
    return event(dict(choices=[dict(index=0, delta=dict(content=content, **extra), finish_reason=reason)]))


def anthropic(kind, **kw):
    return event(dict(type=kind, **kw), kind)


def responses(kind, **kw):
    return event(dict(type="response." + kind, **kw))


def examples():
    yield "chat", "/v1/chat/completions", [
        b"\xef\xbb\xbf: heartbeat\n\n", chat(reasoning_content=SECRET), chat("你"), chat("好"),
        chat(reason="stop"), event(dict(choices=[], usage={})), DONE,
    ]
    yield "responses", "/v1/responses", [
        responses("created"), responses("reasoning_summary_text.delta", delta=SECRET),
        responses("output_text.delta", delta="你"), responses("output_text.delta", delta="好"),
        responses("output_text.done", text="你好"), responses("completed", response={"status": "completed"}),
    ]
    yield "anthropic", "/v1/messages", [
        anthropic("message_start"), anthropic("content_block_start", index=0, content_block=dict(type="thinking")),
        anthropic("content_block_delta", index=0, delta=dict(type="thinking_delta", thinking=SECRET)),
        anthropic("content_block_stop", index=0),
        anthropic("content_block_start", index=1, content_block=dict(type="text", text="")),
        anthropic("content_block_delta", index=1, delta=dict(type="text_delta", text="你")),
        anthropic("content_block_delta", index=1, delta=dict(type="text_delta", text="好")),
        anthropic("content_block_stop", index=1), anthropic("message_delta", delta=dict(stop_reason="end_turn")),
        anthropic("message_stop"),
    ]


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        server = self.server
        plan = server.plan
        size = int(self.headers["Content-Length"])
        body = decode(self.rfile.read(size))
        secret = self.headers.get("Authorization")
        api_key = self.headers.get("x-api-key")
        auth = secret == "Bearer " + KEY and api_key is None
        if plan["kind"] == "anthropic":
            auth = api_key == KEY and secret is None and self.headers.get("anthropic-version") == "2023-06-01"
        server.calls.append((self.path, auth, secret is None and api_key is None, body))
        self.send_response(plan["code"])
        self.send_header("Content-Type", plan["mime"])
        if plan["code"] in (302, 307):
            self.send_header("Location", server.url + "/forbidden")
        if plan["chunked"]:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            for i, piece in enumerate(plan["chunks"]):
                if i == 1 and plan["gate"] is not None:
                    plan["gate"].wait(5)
                if plan["chunked"]:
                    for n in range(0, len(piece), 5):
                        part = piece[n:n + 5]
                        self.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
                else:
                    self.wfile.write(piece)
            if plan["chunked"]:
                self.wfile.write(b"0\r\n\r\n")
        except OSError:
            pass

    def do_GET(self):
        self.server.calls.append(None)
        self.send_error(404)


class Turns(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
        cls.server.url = "http://127.0.0.1:" + str(cls.server.server_port)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setup_turn(self, chunks, kind="chat", code=200, mime="text/event-stream; charset=utf-8",
                   chunked=False, gate=None):
        self.server.calls = []
        self.server.plan = dict(chunks=chunks, kind=kind, code=code, mime=mime, chunked=chunked, gate=gate)
        return dict(baseUrl=self.server.url + ("/" if kind == "anthropic" else "/v1/"),
                    provider=kind, model="synthetic")

    def setUp(self):
        if not ENGINE.is_file() and self._testMethodName not in {
            "test_invalid_request_never_connects", "test_legacy_host_gets_no_input"
        }:
            self.skipTest("Set FLOE_TEST_CORE_HOST to the staged FloeCoreHost")

    def run_child(self, cfg):
        output = []
        try:
            stream(cfg, KEY, DIALOG, output.append)
        except Reject:
            return False, "".join(output)
        return True, "".join(output)

    def test_three_child_protocols(self):
        for kind, path, chunks in examples():
            with self.subTest(kind=kind):
                cfg = self.setup_turn(chunks, kind, chunked=True)
                done, answer = self.run_child(cfg)
                self.assertTrue(done and answer == "你好")
                self.assertEqual(len(self.server.calls), 1)
                route, auth, _, body = self.server.calls[0]
                self.assertTrue(route == path and auth and body["model"] == cfg["model"] and body["stream"])
                expected = {"model", "stream", "max_tokens" if kind == "anthropic" else "store",
                            "input" if kind == "responses" else "messages"}
                self.assertTrue(set(body) == expected and body.get("input", body.get("messages")) == DIALOG)
                if kind != "anthropic":
                    self.assertIs(body.get("store"), False)

    def test_keyless_anthropic_gateway(self):
        chunks = next(parts for kind, _, parts in examples() if kind == "anthropic")
        cfg = self.setup_turn(chunks, "anthropic")
        cfg["baseUrl"] = self.server.url + "/team/v1/"
        output = []
        self.assertIsNone(stream(cfg, "", DIALOG, output.append))
        self.assertTrue("".join(output) == "你好")
        self.assertEqual(len(self.server.calls), 1)
        path, _, keyless, body = self.server.calls[0]
        self.assertTrue(keyless and path == "/team/v1/messages")
        self.assertTrue(body.get("max_tokens") == 4096 and "stream_options" not in body)

    def test_before_completion_and_cancellation(self):
        gate = threading.Event()
        cfg = self.setup_turn([chat("你"), chat("好"), DONE], gate=gate)
        partial = []

        def poll():
            if partial:
                raise Reject("cancelled")

        try:
            with self.assertRaises(Reject):
                stream(cfg, KEY, DIALOG, partial.append, poll)
            self.assertTrue(partial == ["你"])
        finally:
            gate.set()
        self.assertEqual(len(self.server.calls), 1)

    def test_interrupted_child(self):
        for kind, _, chunks in examples():
            cfg = self.setup_turn(chunks[:-1], kind)
            done, answer = self.run_child(cfg)
            self.assertTrue(not done and answer == "你好")
            self.assertEqual(len(self.server.calls), 1)

    def reject(self, cfg, messages=DIALOG, key=KEY, reason=None, emit=lambda _: None):
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf), contextlib.redirect_stdout(buf):
            with self.assertRaises(Reject) as caught:
                stream(cfg, key, messages, emit)
        self.assertTrue(not buf.getvalue() and caught.exception.__context__ is None)
        self.assertTrue(str(caught.exception) in ("disconnected", "tooLarge", "providerFailure", "timeout", "cancelled"))
        if reason:
            self.assertTrue(str(caught.exception) == reason)

    def test_redirect_http_and_bad_mime(self):
        for code in (302, 307, 401, 403, 429, 503, 200):
            self.reject(self.setup_turn([SECRET.encode()], code=code, mime="text/html"))
            self.assertEqual(len(self.server.calls), 1)

    def test_malformed_tools_and_limits(self):
        for kind, parts in [
            ("chat", [chat("你"), event({"error": {"message": SECRET}}), DONE]),
            ("chat", [b"data: " + SECRET.encode() + b"\n\n", DONE]),
            ("chat", [b"data: \xff\n\n", DONE]),
            ("chat", [chat("a", "length"), DONE]), ("chat", [chat(" "), DONE]),
            ("chat", [chat("ok", tool_calls=[{"name": SECRET}]), DONE]),
            ("chat", [chat("a\0b"), DONE]), ("chat", [chat("x"*131072), chat("x"), DONE]),
            ("chat", [b":" + b"x"*262144 + b"\n\n", DONE]),
            ("chat", [b":ignored\n"*60000 + b"\n", DONE]),
            ("responses", [responses("output_text.delta", delta="a"), responses("incomplete")]),
            ("responses", [responses("output_item.added", item={"type": "function_call"})]),
            ("anthropic", [anthropic("content_block_start", index=0, content_block={"type":"tool_use"})]),
            ("anthropic", [anthropic("error", error={"message": SECRET})]),
        ]:
            self.reject(self.setup_turn(parts, kind))
            self.assertEqual(len(self.server.calls), 1)

    def test_keyless_and_multiline(self):
        cfg = self.setup_turn([b'data: {"choices":[\r\ndata: {"delta":{"content":"ok"}}]}\r\n\r\n', DONE])
        output = []
        self.assertIsNone(stream(cfg, "", DIALOG, output.append))
        self.assertTrue(self.server.calls[0][2] and output == ["ok"])

    def test_invalid_request_never_connects(self):
        cfg = self.setup_turn([])
        for url in ("http://localhost", self.server.url+"?q=x", self.server.url+"#x",
                    self.server.url.replace("://", "://bad@"), self.server.url+"\n"):
            self.reject(dict(cfg, baseUrl=url))
        for msg in ([], DIALOG * 22, [{"role": "tool", "content":"a"}],
                    [{"role":"user", "content":"你"*5462}], DIALOG + DIALOG[:1],
                    [{"role":"user", "content":"ok", "extra":1}]):
            self.reject(cfg, messages=msg)
        self.reject(cfg, key="bad\nheader")
        self.assertFalse(self.server.calls)

    def test_emit_error_is_sanitized(self):
        def cancel(_):
            raise RuntimeError(SECRET)
        self.reject(self.setup_turn([chat("ok"), DONE]), emit=cancel)
        self.assertEqual(len(self.server.calls), 1)

    def test_limits_and_expired_stream(self):
        output = []
        self.reject(self.setup_turn([chat("你"*43691), DONE]), emit=output.append)
        self.assertFalse(output)
        self.assertEqual(len(self.server.calls), 1)

    def test_no_retry_on_malformed_wire(self):
        for chunks in ([chat("ok"), b"data: {bad}\n\n", DONE], [chat("ok"), chat(reason="length"), DONE]):
            self.reject(self.setup_turn(chunks))
            self.assertEqual(len(self.server.calls), 1)

    def test_legacy_host_gets_no_input(self):
        cfg = self.setup_turn([])
        with tempfile.TemporaryDirectory() as folder:
            old = Path(folder).resolve() / "old-host"
            old.write_text("#!/bin/sh\nprintf '{}\\n'\nread -r unused\n")
            old.chmod(0o700)
            with patch.object(provider.os, "write", wraps=os.write) as write:
                with self.assertRaises(Reject):
                    provider.stream(cfg, KEY, DIALOG, lambda _: None, engine=old,
                                    poll=lambda: None, verify=lambda: None)
                self.assertEqual(write.call_count, 0)
        self.assertFalse(self.server.calls)

    def test_tls_failure_never_sends_cleartext(self):
        cfg = self.setup_turn([])
        received = []
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(3)

            def refuse():
                conn, _ = listener.accept()
                listener.close()
                with conn:
                    conn.settimeout(2)
                    received.append(conn.recv(16384))
                    conn.sendall(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")

            endpoint = "https://127.0.0.1:%d/v1" % listener.getsockname()[1]
            worker = threading.Thread(target=refuse, daemon=True)
            worker.start()
            self.reject(dict(cfg, baseUrl=endpoint))
            worker.join(4)
        self.assertTrue(len(received) == 1 and received[0].startswith(b"\x16\x03"))
        self.assertTrue(KEY.encode() not in received[0] and SECRET.encode() not in received[0])
        self.assertFalse(self.server.calls)

    def test_deadline_and_read_timeout(self):
        gate = threading.Event()
        cfg = self.setup_turn([chat("ok"), DONE], gate=gate)
        try:
            with patch.object(provider, "_IDLE", 0.5):
                self.reject(cfg, reason="timeout")
        finally:
            gate.set()
        self.assertEqual(len(self.server.calls), 1)


if __name__ == "__main__":
    unittest.main()
