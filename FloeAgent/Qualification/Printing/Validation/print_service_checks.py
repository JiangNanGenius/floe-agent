#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run the shipping Swift print client against two isolated LAN-service fixtures."""
from email import policy
from email.parser import BytesParser
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import argparse
from collections import Counter
import json
import re
import socket
import subprocess
import tempfile
import threading

FILES = {}
COUNTS = {}
POSTS = []
REDIRECTS = []
REQUESTS = []
UPLOAD_FLAGS = []
MODES = ("fixture", "lost-reply", "reported-start", "reported-queue")
FILENAME = r"Floe-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.gcode"


def require(condition, reason):
    if not condition:
        raise AssertionError(reason)


def verify_traffic():
    # Record every request, including unexpected verbs, redirects, query strings
    # and requests a client might ignore after they receive an error.
    reads = {"/server/info", "/api/version", "/api/job",
             "/printer/objects/query?print_stats&virtual_sdcard"}
    metadata = re.compile(r"/(?:server/files/metadata\?filename=|api/files/local/)" + FILENAME)
    uploads = {"/server/files/upload", "/api/files/local"}
    for verb, path in REQUESTS:
        if verb == "GET" and (path in reads or metadata.fullmatch(path)):
            continue
        require(verb == "POST" and path in uploads, "Unexpected command or request target")
    require(not REDIRECTS, "Followed a redirect")
    require(Counter(POSTS) == Counter((path, mode) for path in uploads for mode in MODES),
            "Unexpected upload or automatic retry")
    require(len(UPLOAD_FLAGS) == len(FILES) == len(POSTS), "Missing or rejected upload evidence")
    for moon, fields in UPLOAD_FLAGS:
        require(fields["print"] == "false" and (moon or fields["select"] == "false"),
                "The client requested a print or selection")
    print(f"Verified {len(REQUESTS)} loopback requests, {len(POSTS)} uploads, no start/select/queue commands")


class LocalServer(BaseHTTPRequestHandler):
    def parse_request(self):
        valid = super().parse_request()
        if valid:
            REQUESTS.append((self.command, self.path))
        return valid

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
        if key not in MODES:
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
        mode = self.headers.get("X-Api-Key")
        POSTS.append((self.path, mode))
        moon = self.path == "/server/files/upload"
        require(moon or self.path == "/api/files/local", "Unexpected action endpoint")
        require(mode in MODES, "Unexpected mode")
        n = int(self.headers["Content-Length"])
        require(0 < n < 1000000, "Unexpected request size")
        body = self.rfile.read(n)
        msg = BytesParser(policy=policy.default).parsebytes(
            ("Content-Type: " + self.headers["Content-Type"] + "\r\n\r\n").encode() + body)
        parts = {}
        for part in msg.iter_parts():
            name = part.get_param("name", header="content-disposition")
            require(name and name not in parts, "Missing or duplicate multipart field")
            parts[name] = part
        f = parts.pop("file")
        name, data = f.get_filename(), f.get_payload(decode=True)
        require(name and re.fullmatch(FILENAME, name), "Non-canonical upload filename")
        require(name not in FILES and data == b"; Floe local-only transport fixture\n" * 12000,
                "Duplicate file or changed bytes")
        fields = {k: v.get_payload(decode=True).decode() for k, v in parts.items()}
        expected = (dict(print="false", root="gcodes", checksum=sha256(data).hexdigest()) if moon
                    else dict(print="false", select="false"))
        require(fields == expected, "Unexpected upload options")
        UPLOAD_FLAGS.append((moon, fields))
        FILES[name], COUNTS[name] = data, [moon, 0]
        if mode == "lost-reply":
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        if moon:
            return self.respond(201, item=dict(root="gcodes", path=name),
                                print_started=mode == "reported-start", print_queued=mode == "reported-queue")
        self.respond(201, files=dict(local=dict(path=name)),
                     effectivePrint=mode == "reported-start", effectiveSelect=mode == "reported-queue")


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
            verify_traffic()
        finally:
            server.shutdown()
