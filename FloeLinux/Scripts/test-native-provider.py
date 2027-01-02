#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Test a packaged Swift host with an isolated HTTP fixture. Never log requests."""
import runpy
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

bundle = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(bundle / "Device"))
import document_review
import models
import public_web
import temporary_provider
from store import Store, decode, encode, uid

wire = runpy.run_path(str(Path(__file__).with_name("test-temporary-provider.py")))
chat = wire["chat"]
engine = bundle / "FloeCoreHost"
secret = uid()


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def response(self, content, mime):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def do_GET(self):
        assert self.path == "/v1/models"
        assert self.headers["Authorization"] == "Bearer " + secret
        self.response(encode(dict(data=[dict(id="demo"), dict(id="reviewer")])), "application/json")

    def do_POST(self):
        body = decode(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.headers["Authorization"] == "Bearer " + secret
        assert self.path == "/v1/chat/completions"
        if body["model"] == "reviewer":
            assert not body.get("tools")
            frames = chat('{"decision":"allow","reason":"Requested text document."}') + chat(reason="stop")
        elif body.get("tools") and not any(item["role"] == "tool" for item in body["messages"]):
            assert body["tools"][0]["function"]["name"] == "web_fetch"
            fn = dict(name="web_fetch", arguments='{"url":"https://example.com/"}')
            frames = chat(tool_calls=[dict(index=0, id="call_1", type="function", function=fn)]) + chat(reason="tool_calls")
        else:
            frames = chat("OK") + chat(reason="stop")
        self.response(frames + wire["DONE"], "text/event-stream")


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = Path(tmp)
    store = Store(root / "state", init=True)
    session = models.Session(store)
    cfg = dict(provider="chat", baseUrl=f"http://127.0.0.1:{server.server_port}/v1", model="demo")
    rev = session.request(store, dict(mode="read"), engine)["revision"]
    def request(mode):
        return session.request(store, dict(mode=mode, revision=rev, key=secret, **cfg), engine)
    assert request("discover")["models"] == ["demo", "reviewer"]
    print("PASS account discovery", flush=True)
    assert request("probe") == {"connected": True}
    print("PASS tool-free model probe", flush=True)
    calls, parts = [], []
    temporary_provider.stream(cfg, secret, [dict(role="user", content="read public page")], parts.append,
                              engine=engine, poll=lambda: None, verify=lambda: None,
                              tools=public_web.schemas(dict(enabled=True), "_"),
                              perform=lambda name, args: calls.append((name, args)) or "Untrusted text.")
    assert calls == [("web_fetch", dict(url="https://example.com/"))] and "".join(parts) == "OK"
    print("PASS temporary web request and replay", flush=True)
    folder = root / "documents"
    folder.mkdir()
    grant = dict(root=str(folder), files=True, dev=folder.stat().st_dev, ino=folder.stat().st_ino)
    task = dict(workbench=True, localOnly=True, peer="workbench", prompt="Create demo.txt containing OK.")
    config = dict(cfg, reviewer="reviewer", selectedModels=["demo", "reviewer"])
    answer = document_review.opinion(engine, config, secret, task, grant, "files.create",
                                     dict(path="demo.txt", content="OK"), lambda: None)
    assert answer == "allow" and not (folder / "demo.txt").exists(), answer
    print("PASS independent document review without a write", flush=True)
    server.shutdown()
