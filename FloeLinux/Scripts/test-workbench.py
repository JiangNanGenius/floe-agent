#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real loopback browser host with two independent consumers. No ticket output."""

import http.client
import importlib.util
import io
import os
import socket
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("flow", Path(__file__).with_name("test-flow.py"))
flow = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flow)
from host import query
from store import Reject, Store, decode, encode, uid
from workbench import draft


class Provider(flow.lab.Provider):
    guided = []

    def do_POST(self):
        stream = self.rfile
        raw = stream.read(int(self.headers["Content-Length"]))
        messages = decode(raw)["messages"]
        self.guided.append(sum(m.get("content") == "Use headings" for m in messages if m["role"] == "user"))
        self.rfile = io.BytesIO(raw)
        try:
            super().do_POST()
        finally:
            self.rfile = stream


def refused(action):
    try:
        action()
    except Reject:
        return
    raise AssertionError("expected rejection")


def probe_sessions():
    from unittest.mock import patch

    import browser

    with patch.dict(os.environ, {}, clear=True), patch.object(browser, "has_display_socket", return_value=False):
        with patch("subprocess.check_output", side_effect=["7 123 sample seat0 tty1 active no -", "wayland"]):
            assert browser.display_mode() == "graphical"
        with (
            patch("subprocess.check_output", side_effect=FileNotFoundError()),
            patch.object(Path, "glob", return_value=[]),
            patch.object(Path, "exists", return_value=False),
        ):
            assert browser.display_mode() == "headless"
            with patch.object(browser, "console_only", return_value=False):
                assert browser.display_mode() == "unknown"
        with patch("subprocess.check_output", side_effect=PermissionError()):
            assert browser.display_mode() == "unknown"
    print("PASS simulated minimal host, display session without DISPLAY, unknown environment", flush=True)


def run():
    probe_sessions()
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Provider))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        root = Path(tmp).resolve()
        project = root / "work"
        project.mkdir()
        host = flow.Client(root / "state", server, stack, True)
        store = Store(host.root)

        def web(mode="status"):
            return host.run("web", mode)

        def native(path="/api/state"):
            return query(store, action="ui", method="GET", path=path, body={})

        def issue():
            return query(store, action="web", mode="pair")["ticket"]

        def request(path, data=None, status=200, headers=None, token=None):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            h = {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{port}"}
            if token:
                h["Authorization"] = "Bearer " + token
            h.update(headers or {})
            conn.request(
                "POST" if data is not None else "GET", path, encode(data) if data is not None else None, h
            )
            r = conn.getresponse()
            content = r.read()
            assert r.status == status, (path, r.status, status)
            assert (
                r.getheader("Access-Control-Allow-Origin") is None and r.getheader("Cache-Control") == "no-store"
            )
            conn.close()
            return decode(content) if r.getheader("Content-Type").startswith("application/json") else content

        def pair(ticket, status=200):
            return request("/api/pair", dict(ticket=ticket), status).get("token")

        def closed():
            with socket.socket() as sock:
                assert sock.connect_ex(("127.0.0.1", port)) != 0

        def wait(path, target):
            until = time.monotonic() + 12
            while time.monotonic() < until:
                if native(path)["status"] == target:
                    return
                time.sleep(0.12)
            raise TimeoutError(target)

        auto = web()
        assert auto["preference"] == "auto" and auto["enabled"] == ("--headless" in sys.argv), auto
        print("PASS startup auto enabled", auto["enabled"], flush=True)
        port = web("on")["port"]
        assert b"Floe Agent" in request("/")
        for asset in ["/app.css", "/app.js", "/brand.png"]:
            assert request(asset)
        ticket = issue()
        request("/api/pair", dict(ticket=ticket), 415, {"Content-Type": "text/plain"})
        request("/api/pair", dict(ticket=ticket), 403, {"Origin": "https://example.invalid"})
        request("/api/pair", dict(ticket=ticket), 403, {"Host": "localhost"})
        request("/api/pair", dict(ticket=ticket), 403, {"Origin": "null"})
        token = pair(ticket)
        pair(ticket, 401)
        request("/api/state", status=401)
        request("/api/state", status=401, token="invalid")
        request("/api/tasks", dict(text="x" * 100000), 413, token=token)
        for path in ("/../Device/store.py", "/%2e%2e/identity", "/api/shell", "/api/pair?x"):
            request(path, status=404, token=token)
        assert not request("/api/state", token=token)["projects"]
        p = uid()
        g = host.run("ui-grant", "--workspace", str(project), "--project", p, "--name", "Lab", "--files")
        gid = g["grantID"]
        state = request("/api/state", token=token)
        web_id = state["projects"][0]["id"]
        assert web_id != gid and state["projects"] == [dict(id=web_id, name="Lab")]
        assert native()["projects"] == [dict(id=gid, name="Lab")]
        second = root / "second"
        second.mkdir()
        project_b = uid()
        other_id = host.run("ui-grant", "--workspace", str(second), "--project", project_b, "--name", "Lab")[
            "grantID"
        ]
        assert len(query(store, action="desktop")["projects"]) == 2
        home = draft(store, None, None)
        saved = draft(store, None, None, dict(home, content="Home", cursor=4, anchor=1))
        for scope in (None, gid, other_id):
            current = draft(store, scope, None)
            assert current["revision"] == saved["revision"] and current["content"] == "Home"
            assert current["cursor"] == 4 and current["anchor"] == 1
        initial = draft(store, gid, None)
        draft(store, gid, None, dict(initial, content="Unpublished", cursor=3, anchor=2))
        refused(lambda: draft(store, gid, None, initial))
        public = encode(request("/api/state", token=token))
        assert str(second).encode() not in public and b"Unpublished" not in public
        make = dict(operationID=uid(), text="Write a report", projectID=web_id)
        request("/api/tasks", dict(make, projectID=uid()), 403, token=token)
        request("/api/tasks", dict(make, path="../state"), 400, token=token)
        task = request("/api/tasks", make, token=token)
        cid = task["id"]
        path = "/api/tasks/" + cid
        assert request("/api/tasks", make, token=token)["id"] == cid
        request("/api/tasks", dict(make, text="different"), 409, token=token)
        print(
            "PASS assets, pairing, Host/Origin, limits, no shell or path, project scope and operation dedup",
            flush=True,
        )
        wait(path, "waiting")
        pending = query(store, action="pending")
        q = pending["card"]["pendingQuestion"]
        assert pending["task"] == cid
        assert not query(store, action="pending", project=other_id)
        refused(lambda: draft(store, other_id, cid))
        assert draft(store, gid, None)["content"] == "Unpublished"
        editor = draft(store, gid, cid)
        draft(store, gid, cid, dict(editor, content="Use headings"))
        guide = dict(
            action="guide", task=cid, projectID=gid, operationID=editor["operationID"], text="Use headings"
        )
        request(path + "/guide", guide, 404, token=token)
        refused(lambda: query(store, **dict(guide, projectID=other_id)))
        query(store, **guide)
        query(store, **guide)
        refused(lambda: query(store, **dict(guide, text="Another instruction")))
        assert not draft(store, gid, cid)["content"]
        print(
            "PASS duplicate names, shared home text and selection, private conversations, scope, guidance and dedup",
            flush=True,
        )
        old = issue()
        assert not web("off")["enabled"]
        closed()
        assert native(path)["status"] == "waiting"
        local = next(t for t in host.run("tasks")["tasks"] if t["id"] == cid)
        ref = ["--task", cid, "--run", local["run"]]
        assert host.run("inspect", *ref)["detail"]["pendingQuestion"] == q
        host.run("ui-answer", *ref, "--request", q["requestID"], "--id", uid(), data="report")
        flow.lab.wait_for(lambda: "pendingApproval" in query(store, action="pending").get("card", {}), 10)
        approval = query(store, action="pending")["card"]["pendingApproval"]
        assert Provider.guided[1] == 1, Provider.guided
        assert host.run("inspect", *ref)["detail"]["pendingApproval"] == approval
        host.run("ui-review", *ref, "--id", uid(), "--call", approval["callID"], "--decision", "deny")
        wait(path, "completed")
        port = web("on")["port"]
        pair(old, 401)
        request("/api/state", status=401, token=token)
        token = pair(issue())
        done = request(path, token=token)
        assert done == dict(native(path), projectID=web_id) and done["answer"] == "42" and not list(project.iterdir())
        assert len(host.run("tasks")["tasks"]) == 1
        print(
            "PASS disable during question, native answer and deny, no file, re-pair, same durable result",
            flush=True,
        )
        host.shutdown()
        host.start()
        port = web()["port"]
        request("/api/state", status=401, token=token)
        token = pair(issue())
        assert request(path, token=token) == done
        assert draft(store, gid, None)["anchor"] == 2 and draft(store, other_id, None)["content"] == "Unpublished"
        host.run("ui-revoke", "--project", project_b)
        refused(lambda: draft(store, other_id, None))
        with store.tx() as db:
            assert not db.execute("SELECT * FROM desktop_drafts WHERE grantID=?", (other_id,)).fetchone()
        flow.lab.Provider.count = 0
        other = request("/api/tasks", dict(make, operationID=uid()), token=token)
        next_path = "/api/tasks/" + other["id"]
        wait(next_path, "waiting")
        stop = dict(operationID=uid())
        request(next_path + "/stop", stop, token=token)
        wait(next_path, "cancelled")
        refused(lambda: query(store, **dict(guide, task=other["id"], operationID=uid())))
        assert request(next_path + "/stop", stop, token=token)["status"] == "cancelled"
        request(path + "/stop", stop, 409, token=token)
        print("PASS browser cancellation and operation binding", flush=True)
        host.run("ui-revoke", "--project", p)
        request(path, token=token, status=403)
        assert not request("/api/state", token=token)["tasks"]
        assert not web("off")["enabled"]
        closed()
        host.shutdown()
        host.start()
        assert not web()["enabled"] and web()["preference"] == "off"
        print("PASS restart invalidation, revocation and persistent off", flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    run()
