# SPDX-License-Identifier: MPL-2.0
"""Model source and credential isolation using synthetic HTTP responses and one isolated loopback per language."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import hashlib
import json
import threading
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if (self.path != "/v1/models" or self.headers.get("Authorization") is not None
                or self.headers.get("x-api-key") is not None or self.headers.get("Cookie") is not None):
            self.send_error(400)
            return
        self.server.checks += 1
        rows = [{"id": name, "architecture": {"output_modalities": outputs}} for name, outputs in [
            ("voice-unfamiliar", [" AUDIO "]), ("only-pixels", ["video", "image"]),
            ("mixed", ["audio", "text"]), ("unknown", ["speech", "new-modality"]),
            ("empty", []), ("malformed", [False, "image"]), ("duplicate", ["audio"]),
            ("duplicate", ["text"]), ("duplicate", ["speech"])
        ]]
        body = json.dumps({"data": rows + [{"id": "legacy"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


app, out = [Path(x).resolve() for x in sys.argv[1:]]
catalog = Path(__file__).resolve().parents[2]/"content-hub/providers/ProviderCatalog.json"
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp, HTTPServer(("127.0.0.1", 0), Endpoint) as server:
        server.checks = 0
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        profile = uuid.uuid4().hex
        folder = Path(tmp) / ("FloeSmoke-" + profile)
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_PROVIDER_CHOICES=language,
                   FLOE_TEST_MODELS_PORT=str(server.server_port),
                   FLOE_TEST_CATALOG_118="1" if any(p.get("presetID") == "moonshot-cn"
                       for p in json.loads(catalog.read_bytes())["providers"] if isinstance(p, dict)) else "0",
                   FLOE_TEST_CATALOG=hashlib.sha256(catalog.read_bytes()).hexdigest())
        try:
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
            if (folder/"failure.log").exists():
                raise SystemExit((folder/"failure.log").read_text())
            assert child.returncode == 0 and server.checks == 1
            print("PASS", language, "one anonymous GET on loopback")
            with sqlite3.connect(folder/"desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert db.execute("SELECT count(*) FROM threads").fetchone()==(0,)
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone()==(0,)
                saved = db.execute("SELECT v FROM preferences WHERE k='settings'").fetchone()[0]
                assert "Studio" in saved and "api.openai.com" in saved and "responses" in saved
                assert db.execute("SELECT count(*) FROM preferences WHERE k LIKE 'key/%'").fetchone()==(0,)
                for value in ("discard-this","manual-embed-id","opaque-fixture","private.invalid"):
                    assert value not in saved
            db.close()
            print("PASS", language, "no tasks, queued sends or unsaved preferences persisted")
        finally:
            server.shutdown()
            worker.join()
            if (folder/"choices.log").exists():
                print((folder/"choices.log").read_text(), end="")
