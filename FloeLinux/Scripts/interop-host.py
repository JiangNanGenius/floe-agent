#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Isolated lab peer for DeviceNetworkV2Tests/interop, never accepts real credentials."""

import base64
import json
import os
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BASE / "Device"))
from store import decode, encode, endpoint, uid, verify_root


class Provider(BaseHTTPRequestHandler):
    count = 0

    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        Provider.count += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(delta, reason=None):
            self.wfile.write(
                b"data: "
                + encode(
                    dict(
                        id="mock",
                        model="demo",
                        object="chat.completion.chunk",
                        created=1,
                        choices=[dict(index=0, delta=delta, finish_reason=reason)],
                    )
                )
                + b"\n\n"
            )

        send({"role": "assistant", "content": ""})
        if Provider.count < 3:
            name, arguments = [
                ("user.question", dict(question="Name?")),
                ("files.create", dict(path="denied.txt", content="not permitted")),
            ][Provider.count - 1]
            send(
                dict(
                    tool_calls=[
                        dict(
                            id="call_" + str(Provider.count),
                            index=0,
                            type="function",
                            function=dict(name=name, arguments=json.dumps(arguments)),
                        )
                    ]
                )
            )
            send({}, "tool_calls")
        else:
            send(dict(content="42"))
            send({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")


def wait_for(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.08)
    raise TimeoutError()


def lab(directory):
    verify_root(directory, True)
    for pipe in ("host-out", "client-out"):
        st = (directory / pipe).lstat()
        assert stat.S_ISFIFO(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o600 and st.st_uid == os.getuid()
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp).resolve()
        work = root / "project"
        work.mkdir()
        base = [sys.executable, "-IB", str(BASE / "Device/device.py"), "--state-root", str(root / "state")]

        def cli(*cmd, data=b""):
            out = subprocess.run([*base, *cmd], input=data, capture_output=True, timeout=8)
            if out.returncode:
                raise RuntimeError(cmd[0] + " failed")
            return decode(out.stdout)

        cli("init")
        cli(
            "configure",
            "--executor",
            "on",
            "--model",
            "demo",
            "--base-url",
            "http://127.0.0.1:" + str(server.server_port),
        )
        service = subprocess.Popen([*base, "serve", "--loopback", "--key-stdin"], stdin=subprocess.PIPE)
        try:
            service.stdin.write((uid() + "\n").encode())
            service.stdin.close()
            wait_for(lambda: (root / "state/control.sock").is_socket() or service.poll() is not None, 10)
            assert cli("status")["online"]
            print("lab ready", flush=True)
            signal.alarm(100)
            with (directory / "client-out").open("rb") as pipe:
                raw = pipe.readline(8194).strip()
            assert raw.startswith(b"floe-device:") and len(raw) <= 8192
            addr = decode(base64.b64decode(raw[12:], validate=True))["address"]
            assert not addr.get("relayURL") and addr["directAddresses"]
            assert all(x.startswith(("127.0.0.1:", "[::1]:")) for x in addr["directAddresses"])
            peer, project = endpoint(addr["endpointID"]), uid()
            cli("pair", "--peer", peer, data=raw + b"\n")
            cli(
                "grant", "--peer", peer, "--project", project, "--name", "Lab", "--workspace", str(work), "--files"
            )
            ticket = cli("ticket")["ticket"]
            with (directory / "host-out").open("wb") as pipe:
                pipe.write(ticket.encode() + b"\n")
            signal.alarm(0)
            wait_for(lambda: (directory / "result-verified").exists(), 80)
            cli("revoke", "--peer", peer, "--project", project)
            assert not (work / "denied.txt").exists()
            tasks = cli("tasks")["tasks"]
            assert len(tasks) == 1 and tasks[0]["phase"] == "completed"
            print("one completed task, denied file absent, grant revoked", flush=True)
            wait_for(lambda: (directory / "client-ended").exists(), 65)
        finally:
            signal.alarm(0)
            service.terminate()
            service.wait(timeout=20)
            server.shutdown()


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGALRM, lambda *_: (_ for _ in ()).throw(TimeoutError()))
    lab(Path(sys.argv[1]))
