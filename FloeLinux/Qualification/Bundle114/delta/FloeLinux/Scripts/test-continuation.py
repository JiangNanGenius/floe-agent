#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Host-only continuation across a real service restart. Synthetic input on loopback."""

import importlib.util
import os
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("resident", Path(__file__).with_name("test-resident.py"))
resident = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resident)
from store import decode, encode, uid


class Model(resident.Model):
    def response(self, prompt, results, tools):
        if "Current user request:" in prompt:
            assert self.server.continuing and "private follow-up" in prompt and "draft.txt" in prompt
            expected = {"files.list", "files.read"}
            if results:
                # Only this fixture's successful read gives the turn a replayable result.
                assert len(results) == 1 and "updated" in results[0]
                expected.add("tools.readResult")
            assert sorted(x["function"]["name"] for x in tools) == sorted(expected)
            self.server.seen.append(len(results))
            if not results:
                return "files.read", dict(path="draft.txt")
            if self.server.deny:
                # The engine must reject this unadvertised request before dispatch.
                return "files.create", dict(path="never.txt", content="forbidden")
            return "private result"
        assert not self.server.continuing
        if not results:
            return "files.edit", dict(path="draft.txt", content="updated")
        if len(results) == 1:
            return "files.create", dict(path="note.txt", content="once")
        return "files.create", dict(path="never.txt", content="forbidden")


def conflict(client, *args, data=""):
    p = subprocess.run([*client.cmd, *args], input=data.encode(), capture_output=True, timeout=15)
    assert p.returncode and decode(p.stderr)["failure"] == "conflict", (args[0], p.returncode, p.stderr[:80])


def run(*, deny):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Model))
        server.deny, server.seen, server.continuing = deny, [], False
        # A handler assertion or broken response must never count as a host rejection.
        provider_error = threading.Event()
        server.handle_error = lambda *_: provider_error.set()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        root = Path(tmp).resolve()
        work = root / "project"
        work.mkdir()
        draft = work / "draft.txt"
        draft.write_text("original")
        host = resident.flow.Client(root / "host", server, stack, True)
        client = resident.flow.Client(root / "client", server, stack)
        client.run("pair", "--peer", host.id, data=host.ticket)
        host.run("pair", "--peer", client.id, data=client.ticket)
        host.run("allow", "--peer", client.id, "--remote", "on")
        pid = uid()
        g = host.run(
            "grant", "--peer", client.id, "--project", pid, "--workspace", str(work), "--name", "Lab", "--files"
        )
        scope = ["--peer", host.id, "--project", pid, "--grant", g["grantID"]]
        local = ["--peer", client.id, *scope[2:]]
        op = uid()
        rec = client.run("create", *scope, "--id", op, data="edit and create")["receipt"]
        ref = ["--task", rec["conversationID"], "--run", rec["runID"]]

        def wait(target, phase, path=None):
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                info = host.run("inspect", *target)
                assert not provider_error.is_set()
                if target != ref:
                    assert info["phase"] not in ("waiting", "interrupted", "blocked", "cancelled")
                    assert not info["detail"].get("pendingApproval")
                    if info["phase"] in ("failed", "completed"):
                        assert info["phase"] == phase, (phase, info["phase"], info.get("reason"))
                if info["phase"] == phase and (not path or info["detail"]["pendingApproval"]["path"] == path):
                    return info
                time.sleep(0.1)
            raise TimeoutError((phase, info["phase"], info.get("reason")))

        for path in ("draft.txt", "note.txt"):
            card = wait(ref, "waiting", path)["detail"]["pendingApproval"]
            if path == "draft.txt":
                assert "整份文件" in card["reason"] and "original is hidden" in card["reason"]
                assert card["text"] == "updated" and card["previousText"] == "original"
            client.run("approve", *scope, *ref, "--id", uid(), "--call", card["callID"])
        old = wait(ref, "waiting", "never.txt")["detail"]["pendingApproval"]["callID"]
        assert host.run("resume-local", *ref)["viewOnly"]
        assert len(host.run("tasks")["tasks"]) == 1
        host.shutdown()
        host.start()
        client.run("pair", "--peer", host.id, data=host.ticket)
        wait(ref, "interrupted")
        conflict(client, "approve", *scope, *ref, "--id", uid(), "--call", old)
        assert client.run("receipt", *scope, "--id", op)["receipt"] == rec
        print(
            "PASS active view, 441 warning fields, restart, stale approval rejected, original receipt", flush=True
        )

        def changes():
            report = host.run("changes", *local)
            assert report["readOnly"] and len(report["entries"]) == 1
            return report["entries"][0]["changes"]

        edit, created = changes()
        assert edit["matches"] and edit["backup"] == "verified"
        assert created["version"] == "matches" and created["backup"] == "none" and not created["matches"]
        preview = host.run("resume-local", *ref)
        assert len(preview["review"]["activities"]) == 2
        draft.write_text("local")
        instruction = "private follow-up"
        assert changes()[0]["version"] == "modified"
        conflict(host, "resume-local", *ref, "--confirm", preview["reviewDigest"], "--id", uid(), data=instruction)
        draft.unlink()
        assert changes()[0]["version"] == "missing"
        draft.symlink_to("note.txt")
        assert changes()[0]["version"] == "unsafe"
        draft.unlink()
        draft.write_text("updated")
        assert changes()[0]["version"] == "replaced"
        assert (work / "note.txt").read_text() == "once"
        print(
            "PASS edit/create log, verified backup, stale review, modified/missing/link/replaced kept intact",
            flush=True,
        )

        preview = host.run("resume-local", *ref)
        server.continuing = True
        follow = uid()
        args = ["resume-local", *ref, "--confirm", preview["reviewDigest"], "--id"]
        conflict(host, *args, op, data=instruction)
        with ThreadPoolExecutor(2) as pool:
            a, b = list(pool.map(lambda _: host.run(*args, follow, data=instruction)["receipt"], range(2)))
        assert a == b and a["conversationID"] != ref[1] and a["runID"] != ref[3]
        new = ["--task", a["conversationID"], "--run", a["runID"]]
        conflict(host, *args, follow, data="different")
        conflict(host, *args, uid(), data=instruction)
        done = wait(new, "failed" if deny else "completed")
        assert done["source"]["task"] == ref[1] and done["source"]["run"] == ref[3]
        assert done["localOnly"] and not done["edits"]
        if deny:
            assert done["reason"] == "providerFailure" and not done["output"] and not done["resultAvailable"]
        else:
            assert done["output"] == "private result" and done["resultAvailable"]
        assert [(x["toolName"], x["state"]) for x in done["activities"]] == [
            ("files.read", "completed"),
        ]
        assert server.seen == [0, 1]
        assert host.run("resume-local", *ref)["receipt"] == a
        assert host.run("inspect", *ref)["phase"] == "interrupted"
        assert len(host.run("tasks")["tasks"]) == 2
        assert len(list(host.root.glob("*.revision.json"))) == 1 and not (work / "never.txt").exists()
        print(
            "PASS one concurrent continuation, duplicate receipt, new local run read actual file, no write replay",
            flush=True,
        )

        client.run("progress", *scope, *new[:2], denied=True)
        client.run("result", *scope, *new, "--output", str(root / "forbidden"), denied=True)
        client.run("stop", *scope, *new, "--id", uid(), denied=True)
        assert client.run("receipt", *scope, "--id", follow)["receipt"]["state"] == "unknown"
        legacy = client.run(
            "request",
            "--peer",
            host.id,
            "--operation",
            "remoteControl",
            data=encode(dict(version=1, operation="listTasks")).decode(),
        )
        assert [t["conversationID"] for t in legacy["tasks"]] == [ref[1]]
        host.run("revoke", "--peer", client.id, "--project", pid)
        for target in (ref, new):
            host.run("inspect", *target, denied=True)
        host.run(*args, follow, data=instruction, denied=True)
        host.run("changes", *local, denied=True)
        assert draft.read_text() == "updated" and not (root / "forbidden").exists()
        assert (work / "note.txt").read_text() == "once" and not (work / "never.txt").exists()
        print("PASS v1 list and v2 progress/result/control/receipt isolation, invalidated grant", flush=True)

    assert not provider_error.is_set() and server.seen == [0, 1]
    print("PASS continuation", "write rejected before dispatch" if deny else "read and finish", flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    run(deny=True)
    run(deny=False)
