#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Two real CLI processes, a disposable project and a loopback provider only."""

import importlib.util
import json
import os
import socket
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("flow", Path(__file__).with_name("test-flow.py"))
flow = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flow)
from store import decode, encode, uid


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = decode(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        prompt = next(m["content"] for m in messages if m["role"] == "user")
        results = [m["content"] for m in messages if m["role"] == "tool"]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(delta, reason=None):
            chunk = dict(
                id="mock",
                object="chat.completion.chunk",
                model="demo",
                created=1,
                choices=[dict(index=0, delta=delta, finish_reason=reason)],
            )
            self.wfile.write(b"data: " + encode(chunk) + b"\n\n")

        send(dict(role="assistant", content=""))
        response = self.response(prompt, results, request.get("tools", []))
        if isinstance(response, tuple):
            name, args = response
            action = dict(name=name, arguments=json.dumps(args))
            send(dict(tool_calls=[dict(index=0, id=f"call{len(results)}", type="function", function=action)]))
            send({}, "tool_calls")
        else:
            send(dict(content=response))
            send({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")

    def response(self, prompt, results, tools):
        if prompt.startswith("edit") and not results:
            return "files.edit", dict(path="draft.txt", content=prompt.split()[1])
        return "Done"


def run():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Model))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        root = Path(tmp).resolve()
        work = root / "project"
        work.mkdir()
        draft = work / "draft.txt"
        draft.write_text("original")
        host = flow.Client(root / "host", server, stack, True)
        client = flow.Client(root / "client", server, stack)

        def pair():
            client.run("pair", "--peer", host.id, data=host.ticket)

        pair()
        host.run("pair", "--peer", client.id, data=client.ticket)
        project = uid()
        g = host.run(
            "grant",
            "--peer",
            client.id,
            "--project",
            project,
            "--workspace",
            str(work),
            "--name",
            "Lab",
            "--files",
        )
        scope = ["--peer", host.id, "--project", project, "--grant", g["grantID"]]

        def start(prompt, op=None):
            r = client.run("create", *scope, "--id", op or uid(), data=prompt)["receipt"]
            return ["--task", r["conversationID"], "--run", r["runID"]]

        def wait(ref, phase):
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                info = host.run("inspect", *ref)
                if info["phase"] == phase:
                    return info
                time.sleep(0.08)
            raise TimeoutError(phase)

        def approval(ref):
            return wait(ref, "waiting")["detail"]["pendingApproval"]

        def approve(ref, card, op):
            return client.run("approve", *scope, *ref, "--call", card["callID"], "--id", op)["receipt"]

        first = start("edit revised")
        card = approval(first)
        assert card["path"] == "draft.txt" and card["previousText"] == "original" and card["text"] == "revised"
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stalled:
            stalled.connect(str(host.root / "control.sock"))
            stalled.sendall(b"{")
            time.sleep(0.1)
            started = time.monotonic()
            assert host.run("status")["online"]
            delay = time.monotonic() - started
            assert delay < 2, delay
        second = start("quick")
        assert wait(second, "completed")["output"] == "Done"
        assert draft.read_text() == "original"
        op = uid()
        accepted = approve(first, card, op)
        done = wait(first, "completed")
        assert accepted["state"] == "accepted" and done["resultAvailable"]
        assert approve(first, card, op) == accepted
        assert len(done["edits"]) == 1
        record = host.root / (card["callID"] + ".revision.json")
        assert decode(record.read_bytes())["previousText"] == "original"
        restored = host.run("export-revision", "--approval", card["callID"])
        copy = host.root / restored["file"]
        assert copy.read_text() == "original" and copy.stat().st_mode & 0o777 == 0o600
        assert draft.read_text() == "revised"
        for path in (record.name, "../host/" + record.name, str(record)):
            client.run("result", *scope, *first, "--path", path, "--output", str(root / "forbidden"), denied=True)
            assert not (root / "forbidden").exists()
        client.run("result", *scope, *first, "--path", "draft.txt", "--output", str(root / "saved"))
        assert (root / "saved").read_text() == "revised"
        print(
            "PASS parallel completion during approval, status with stalled reader",
            round(delay, 3),
            "seconds, edit, recovery and result",
            flush=True,
        )

        race = start("edit stale")
        old = approval(race)
        draft.write_text("local")
        approve(race, old, uid())
        assert not wait(race, "completed")["edits"] and draft.read_text() == "local"
        one = start("edit first")
        two = start("edit second")
        left, right = approval(one), approval(two)
        assert left["previousText"] == right["previousText"] == "local"
        queued = start("queued")
        assert host.run("inspect", *queued)["phase"] == "queued"
        host.run("cancel-local", *queued, "--id", uid())
        assert wait(queued, "cancelled")["output"] == ""
        print("PASS queued stop without waiting for either approval", flush=True)
        approve(two, right, uid())
        assert len(wait(two, "completed")["edits"]) == 1
        approve(one, left, uid())
        assert not wait(one, "completed")["edits"] and draft.read_text() == "second"
        assert len(list(host.root.glob("*.revision.json"))) == 2
        print(
            "PASS competing proposals on one version, only selected update committed, backups private", flush=True
        )
        cancel = start("edit cancelled")
        approval(cancel)
        stop = uid()
        host.run("cancel-local", *cancel, "--id", stop)
        assert not wait(cancel, "cancelled")["resultAvailable"]
        ack = host.run("cancel-local", *cancel, "--id", stop)["receipt"]
        assert client.run("receipt", *scope, "--id", stop)["receipt"] == ack
        assert ack["response"]["stop"]["terminal"]["outcome"] == "cancelled"
        print("PASS concurrent update refused, cancellation and stable receipt", flush=True)

        create = uid()
        interrupted = start("edit interrupted", create)
        approval(interrupted)
        before = client.run("progress", *scope, *interrupted[:2])["nextCursor"]
        original = host.id
        if sys.platform == "linux":
            children = [
                Path("/proc") / pid
                for file in Path(f"/proc/{host.service.pid}/task").glob("*/children")
                for pid in file.read_text().split()
            ]
            assert children and any((p / "comm").read_text().strip() == "FloeCoreHost" for p in children)
        host.service.kill()
        host.service.wait(timeout=8)
        if sys.platform == "linux":
            flow.lab.wait_for(lambda: not any(p.exists() for p in children), 5)
        host.start()
        assert not list(host.root.glob(".run-*"))
        assert host.id == original
        pair()
        assert start("edit interrupted", create) == interrupted
        info = wait(interrupted, "interrupted")
        assert info["reason"] == "serviceRestarted" and not info["resultAvailable"]
        after = client.run("progress", *scope, *interrupted[:2], "--after", before)
        assert after["changed"] and after["detail"]["lastTerminal"]["outcome"] == "interrupted"
        assert not host.run("inspect", *interrupted, "--after", info["nextCursor"])["changed"]
        assert len(host.run("tasks")["tasks"]) == 8 and draft.read_text() == "second"
        print(
            "PASS hard restart, same identity, cursor resume, duplicate create, no side effect replay", flush=True
        )

        revoke = start("edit revoked")
        latest = approval(revoke)
        host.run("revoke", "--peer", client.id, "--project", project)
        client.run("approve", *scope, *revoke, "--call", latest["callID"], "--id", uid(), denied=True)
        host.run("inspect", *revoke, denied=True)
        flow.lab.wait_for(
            lambda: any(t["id"] == revoke[1] and t["phase"] == "blocked" for t in host.run("tasks")["tasks"]), 8
        )
        assert draft.read_text() == "second"
        assert len(list(host.root.glob("*.revision.json"))) == 2
        print("PASS revoked approval rejected, two edits committed", flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    run()
