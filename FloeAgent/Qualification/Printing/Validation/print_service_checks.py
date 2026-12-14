#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run the shipping Swift print client against two isolated LAN-service fixtures."""
from email import policy
from email.parser import BytesParser
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import argparse
import json
import socket
import subprocess
import tempfile
import threading

FILES = {}
COUNTS = {}
POSTS = []
REDIRECTS = []


class LocalServer(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, code=200, **fields):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(fields).encode())

    def do_GET(self):
        path = self.path.split("?")[0]
        key = self.headers.get("X-Api-Key")
        if path == "/trap":
            REDIRECTS.append(path)
            return self.respond(403)
        if key == "redirect":
            self.send_response(302)
            self.send_header("Location", "/trap")
            self.end_headers()
            return
        if key not in ("fixture", "lost-reply"):
            return self.respond(401)
        if path == "/server/info":
            return self.respond(result=dict(moonraker_version="fixture", components=["file_manager"]))
        if path == "/api/version":
            return self.respond(api="0.1", server="fixture")
        moon = path.startswith(("/server/", "/printer/"))
        if path.startswith("/api/files/local/") or path == "/server/files/metadata":
            name = self.path.split("filename=")[1] if moon else path.split("/")[-1]
            if name not in FILES:
                return self.respond(404)
            size = len(FILES[name])
            if moon:
                return self.respond(result=dict(filename=name, size=size))
            return self.respond(path=name, origin="local", size=size)
        if path not in ("/api/job", "/printer/objects/query"):
            return self.respond(404)
        name = next((k for k in reversed(FILES) if COUNTS[k][0] == moon), "")
        index = min(4, COUNTS[name][1]) if name else 0
        if name:
            COUNTS[name][1] += 1
        state = ["standby", "printing", "printing", "paused", "complete"][index]
        filename = ["", "foreign.gcode", name, name, name][index]
        progress = [0, 0.6, 0.375, 0.4, 1.0][index]
        if moon:
            return self.respond(result=dict(status=dict(print_stats=dict(state=state, filename=filename),
                                                        virtual_sdcard=dict(progress=progress))))
        return self.respond(state="Operational" if index in [0, 4] else state.title(),
                            job=dict(file=dict(path=filename, origin="local")), progress=dict(completion=progress*100))

    def do_POST(self):
        POSTS.append(self.path)
        moon = self.path == "/server/files/upload"
        assert moon or self.path == "/api/files/local"
        n = int(self.headers["Content-Length"])
        assert 0 < n < 1000000
        body = self.rfile.read(n)
        msg = BytesParser(policy=policy.default).parsebytes(
            ("Content-Type: " + self.headers["Content-Type"] + "\r\n\r\n").encode() + body)
        parts = {p.get_param("name", header="content-disposition"): p for p in msg.iter_parts()}
        f = parts.pop("file")
        name, data = f.get_filename(), f.get_payload(decode=True)
        assert name not in FILES and data == b"; Floe local-only transport fixture\n" * 12000
        fields = {k: v.get_payload(decode=True).decode() for k, v in parts.items()}
        assert fields == (dict(print="false", root="gcodes", checksum=sha256(data).hexdigest()) if moon
                          else dict(print="false", select="false"))
        FILES[name], COUNTS[name] = data, [moon, 0]
        if self.headers["X-Api-Key"] == "lost-reply":
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        if moon:
            return self.respond(201, item=dict(root="gcodes", path=name), print_started=False, print_queued=False)
        self.respond(201, files=dict(local=dict(path=name)), effectivePrint=False, effectiveSelect=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--simulator", help="Booted UDID under the simulator lock")
    simulator = parser.parse_args().simulator
    target = ["-sdk", "iphonesimulator"] if simulator else []
    arch = ["-target", "arm64-apple-ios26.0-simulator"] if simulator else []
    runner = ["xcrun", "simctl", "spawn", simulator] if simulator else []
    here = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory() as stage, ThreadingHTTPServer(("127.0.0.1", 0), LocalServer) as server:
        binary = Path(stage) / "printer-check"
        subprocess.run(["xcrun", *target, "swiftc", *arch, "-swift-version", "6", "-parse-as-library", "-o", binary,
                        here.parents[2] / "FloeApp/Space/Printing/PrinterTransport.swift",
                        here / "PrintServiceChecks.swift"], check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([*runner, binary, str(server.server_port)], check=True, timeout=90)
            assert len(POSTS) == 4 and len(FILES) == 4 and not REDIRECTS
        finally:
            server.shutdown()
