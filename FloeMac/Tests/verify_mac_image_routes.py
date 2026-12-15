"""Exercise the live Mac image tools against a local synthetic provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
import json
import subprocess
import sys


class Fixture(BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        payload = json.dumps({"created": 1, "data": [
            {"b64_json": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}
        ]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


app, out = map(Path, sys.argv[1:3])
out.mkdir(parents=True, exist_ok=False)
report = out / "checks.json"
with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    try:
        with (out / "app.log").open("wb") as log:
            subprocess.run([app / "Contents/MacOS/Floe Agent", "--mac-image-routes-only",
                            "--project-task-fixture", f"http://127.0.0.1:{server.server_port}/v1",
                            "--unified-smoke-report", report], stdout=log, stderr=log, check=True, timeout=90)
    finally:
        server.shutdown()
checks = json.loads(report.read_bytes())
print(len(checks), {k: v for k, v in checks.items() if v is not True})
assert checks.get("taskFileAndDigest") and checks.get("requiresApproval")
assert all(value is True for value in checks.values())
