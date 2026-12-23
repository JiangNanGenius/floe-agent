#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real CLI, core and two loopback providers. Only aggregate checks leave the fixture."""

import importlib.util
import io
import os
import subprocess
import tempfile
import threading
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("resident", Path(__file__).with_name("test-resident.py"))
res = importlib.util.module_from_spec(spec)
spec.loader.exec_module(res)
from host import query
from store import Reject, Store, decode, encode, uid


class Provider(res.Model):
    def do_POST(self):
        stream = self.rfile
        raw = stream.read(int(self.headers["Content-Length"]))
        auth = self.headers.get("Authorization", "").strip()
        expected = self.server.expected
        self.server.calls.append(
            (auth == "Bearer " + expected if expected else auth in ("", "Bearer"), b"first" in raw)
        )
        self.rfile = io.BytesIO(raw)
        try:
            super().do_POST()
        finally:
            self.rfile = stream

    def response(self, prompt, results, tools):
        if "pause" in prompt:
            self.server.gate.wait(10)
        return "Done"


def denied(work, reason=None):
    try:
        work()
    except Reject as exc:
        assert not reason or str(exc) == reason
    else:
        raise AssertionError("Unexpected authorization")


def run():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:

        def server():
            s = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Provider))
            s.gate = threading.Event()
            s.expected = ""
            s.calls = []
            s.url = "http://127.0.0.1:" + str(s.server_port)
            threading.Thread(target=s.serve_forever, daemon=True).start()
            stack.callback(s.shutdown)
            return s

        a, b = server(), server()
        root = Path(tmp).resolve()
        work = root / "lab"
        work.mkdir()
        host = res.flow.Client(root / "state", a, stack)
        store = Store(host.root)
        project = host.run("ui-grant", "--workspace", str(work), "--project", uid(), "--name", "Lab")["grantID"]

        def call(**req):
            return query(store, **req)

        def read():
            return call(action="provider", mode="read")

        def change(url, key="", provider="chat", revision=None):
            return call(
                action="provider",
                mode="save",
                revision=revision or read()["revision"],
                provider=provider,
                baseUrl=url,
                model="demo",
                key=key,
            )

        def start(prompt):
            return call(
                action="compose", mode="start", projectID=project, text=prompt, operationID=uid(), files=[]
            )

        def wait(t):
            def done():
                result = call(action="compose", mode="read", task=t["id"])
                assert result["status"] not in ("failed", "interrupted")
                return result["status"] == "completed" and result["answer"] == "Done"

            res.flow.lab.wait_for(done, 12)

        first = read()
        assert not first["enabled"] and not first["authenticated"]
        for bad in [
            "http://example.invalid",
            "https://user@example.invalid",
            a.url + "?q=x",
            a.url + "#x",
            a.url + "\\@example.invalid",
            "https://example.invalid:70000",
        ]:
            denied(lambda: change(bad))
        denied(lambda: change(a.url, provider="unknown"))
        denied(lambda: change(a.url, key=uid() + "\n"))
        assert read() == first
        for name in ("anthropic", "responses"):
            change(a.url, provider=name)
            assert read()["provider"] == name
        a.expected = uid()
        change(a.url, a.expected)
        denied(lambda: change(b.url, revision=first["revision"]), "conflict")
        assert read()["authenticated"]
        with store.tx() as db:
            cfg = store.config(db)
            assert not any(cfg[k] for k in ("center", "executor", "forwarder")) and "baseUrl" not in cfg
        public = call(action="ui", method="GET", path="/api/state", body={})
        assert a.url.encode() not in encode(public) and "modelBinding" not in public
        denied(lambda: call(action="ui", method="POST", path="/api/provider", body={}))
        original = dict(
            action="compose",
            mode="start",
            projectID=project,
            operationID=uid(),
            text="first pause",
            modelBinding=call(action="desktop")["modelBinding"],
            files=[],
        )
        t = call(**original)
        res.flow.lab.wait_for(lambda: bool(a.calls), 8)
        denied(lambda: change(b.url), "busy")
        failed = subprocess.run(
            [*host.cmd, "configure", "--base-url", b.url, "--model", "demo"], capture_output=True
        )
        assert failed.returncode and decode(failed.stderr)["failure"] == "busy"
        a.gate.set()
        wait(t)
        assert a.calls == [(True, True)] and not b.calls
        assert a.expected.encode() not in encode(read())
        for file in host.root.rglob("*"):
            if file.is_file():
                assert a.expected.encode() not in file.read_bytes()
        print(
            "PASS local override, URL/protocol checks, busy CLI and GTK, temporary auth on wire, no stored key or Web control",
            flush=True,
        )
        host.shutdown()
        host.start()
        assert not read()["authenticated"] and read()["temporary"]
        denied(lambda: start("expired"), "unavailable")
        change(a.url, a.expected)
        change(b.url)
        assert call(**original)["id"] == t["id"]
        denied(lambda: call(**dict(original, operationID=uid())), "conflict")
        detail = call(action="compose", mode="read", task=t["id"])
        assert detail["answer"] == "Done" and detail["modelChanged"] and not detail["follow"]
        denied(
            lambda: call(
                action="compose",
                mode="follow",
                task=t["id"],
                projectID=project,
                run=t["run"],
                operationID=uid(),
                text="again",
            ),
            "conflict",
        )
        wait(start("second"))
        assert b.calls == [(True, False)]
        call(action="provider", mode="reset", revision=read()["revision"])
        assert not read()["custom"] and not read()["enabled"]
        print(
            "PASS service restart requires re-entry, no key/history at B, original readable, keyless execution, restore device settings",
            flush=True,
        )
        legacy = res.flow.Client(root / "old", a, stack, True)
        legacy.shutdown()
        legacy.start()
        legacy_store = Store(legacy.root)
        info = query(legacy_store, action="provider", mode="read")
        assert info["authenticated"] and not info["custom"]
        legacy.run("configure", "--base-url", b.url)

        def reloaded():
            try:
                return not query(legacy_store, action="provider", mode="read")["authenticated"]
            except (OSError, ValueError, Reject):
                return False

        res.flow.lab.wait_for(reloaded, 10)
        legacy.run("configure", "--base-url", a.url)
        res.flow.lab.wait_for(reloaded, 10)
        print("PASS legacy CLI startup credential bound across address changes", flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    run()
