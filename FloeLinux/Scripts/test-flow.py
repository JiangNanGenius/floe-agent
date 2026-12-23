#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Two complete CLI processes and a synthetic streaming provider on loopback."""

import base64
import importlib.util
import os
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path

BASE = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(BASE / "Device"))
from store import decode, endpoint, uid

spec = importlib.util.spec_from_file_location("lab", Path(__file__).with_name("interop-host.py"))
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class Client:
    def __init__(self, root, server, stack, executor=False):
        self.root = root
        entry = [sys.executable, "-IB", str(BASE / "Device/device.py")]
        if (BASE / "floe-linux").is_file():
            entry = [str(BASE / "floe-linux"), "device"]
        self.cmd = [*entry, "--state-root", str(root)]
        self.run("init")
        if executor:
            self.run(
                "configure",
                "--executor",
                "on",
                "--base-url",
                "http://127.0.0.1:" + str(server.server_port),
                "--model",
                "demo",
            )
        stack.callback(self.shutdown)
        self.start()

    def start(self):
        self.service = subprocess.Popen([*self.cmd, "serve", "--loopback", "--key-stdin"], stdin=subprocess.PIPE)
        self.service.stdin.write((uid() + "\n").encode())
        self.service.stdin.close()

        def online():
            if not (self.root / "control.sock").is_socket():
                return False
            try:
                return self.run("status")["online"]
            except RuntimeError:
                return False

        lab.wait_for(online, 8)
        self.ticket = self.run("ticket")["ticket"]
        self.id = endpoint(decode(base64.b64decode(self.ticket[12:]))["address"]["endpointID"])

    def run(self, *args, data="", denied=False):
        result = subprocess.run([*self.cmd, *args], input=data.encode(), capture_output=True, timeout=20)
        if denied:
            assert result.returncode and decode(result.stderr)["failure"] == "notShared"
            return
        if result.returncode:
            raise RuntimeError(args[0] + " failed")
        return decode(result.stdout)

    def shutdown(self):
        self.service.terminate()
        self.service.wait(timeout=18)
        assert not (self.root / "control.sock").exists()


def run():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), lab.Provider))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        root = Path(tmp).resolve()
        project = root / "project"
        project.mkdir()
        sender = Client(root / "sender", server, stack)
        host = Client(root / "host", server, stack, True)
        for a, b in ((sender, host), (host, sender)):
            a.run("pair", "--peer", b.id, data=b.ticket)
        pid = uid()
        host.run(
            "grant", "--peer", sender.id, "--project", pid, "--workspace", str(project), "--name", "Lab", "--files"
        )
        (item,) = sender.run("projects", "--peer", host.id)["projects"]
        assert item["projectID"] == pid
        scope = ["--peer", host.id, "--project", pid, "--grant", item["grantID"]]
        op = uid()
        sender.run("create", *scope, "--id", op, data="Write a report")
        rec = sender.run("receipt", *scope, "--id", op)["receipt"]
        assert sender.run("create", *scope, "--id", op, data="Write a report")["receipt"] == rec
        task = [*scope, "--task", rec["conversationID"]]
        run_ref = [*task, "--run", rec["runID"]]
        cursor = []
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            snapshot = sender.run("progress", *task, *cursor)
            cursor = ["--after", snapshot["nextCursor"]]
            if not snapshot["changed"]:
                time.sleep(0.12)
                continue
            d = snapshot["detail"]
            if "lastTerminal" in d:
                assert d["lastTerminal"]["outcome"] == "completed"
                break
            if "pendingQuestion" in d:
                q = d["pendingQuestion"]
                question = q["questions"][0]
                sender.run(
                    "answer",
                    *run_ref,
                    "--id",
                    uid(),
                    "--request",
                    q["requestID"],
                    "--question",
                    question["questionID"],
                    "--revision",
                    str(question["revision"]),
                    data="report",
                )
            if "pendingApproval" in d:
                sender.run("approve", *run_ref, "--id", uid(), "--call", d["pendingApproval"]["callID"])
        else:
            raise TimeoutError()
        assert len(host.run("tasks")["tasks"]) == 1
        sender.run("result", *run_ref, "--output", str(root / "result"))
        assert (root / "result").read_bytes() == b"42"
        assert (project / "denied.txt").exists()
        (project / "large").write_bytes(os.urandom(500000))
        sender.run("result", *run_ref, "--path", "large", "--output", str(root / "large"))
        assert (root / "large").read_bytes() == (project / "large").read_bytes()
        host.run("revoke", "--peer", sender.id, "--project", pid)
        sender.run("receipt", *scope, "--id", op, denied=True)
        sender.run("result", *run_ref, "--output", str(root / "revoked"), denied=True)
        assert not (root / "revoked").exists()
        print(
            "PASS two daemons, authenticated project, recovery, answer, approval, verified result/file, revocation"
        )


if __name__ == "__main__":
    os.umask(0o077)
    run()
