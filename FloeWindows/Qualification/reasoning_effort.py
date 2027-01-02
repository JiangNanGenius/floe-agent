# SPDX-License-Identifier: MPL-2.0
"""Windows composer -> installed Swift host -> synthetic loopback provider, no accounts."""
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import ThreadingHTTPServer

fixture = runpy.run_path(str(Path(__file__).resolve().parents[1]/"Core/scripts/mock_endpoint_test.py"))


class Endpoint(fixture["MockHandler"]):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.endswith("/chat/completions"):
            proto, value = "chat", body.get("reasoning_effort", "omitted")
        elif self.path.endswith("/responses"):
            proto, value = "responses", body.get("reasoning", {}).get("effort", "omitted")
        elif self.path.endswith("/messages"):
            proto, value = "anthropic", body.get("output_config", {}).get("effort", "omitted")
        else:
            self.send_error(404)
            return
        assert body.get("max_output_tokens" if proto=="responses" else "max_tokens") == 2048, proto
        if len(self.server.calls)==7:
            assert not any(key in body for key in ("reasoning", "thinking", "reasoning_effort", "enable_thinking"))
        self.server.calls.append((proto,value))
        events = fixture[proto+("_completion" if proto=="chat" else "")+"_final"]()
        if len(self.server.calls)==2:
            events = [part.replace(b'"finish_reason": "stop"', b'"finish_reason": "length"') for part in events]
        if proto=="responses" and value=="high":
            for _ in range(500):
                if self.server.release.exists():
                    break
                time.sleep(.025)
            else:
                self.send_error(408)
                return
        self._sse(events)


app, images = [Path(x).resolve() for x in sys.argv[1:]]
images.mkdir(parents=True,exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1",0),Endpoint) as server:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        for label in ("zh-wide","en-compact"):
            with tempfile.TemporaryDirectory() as tmp:
                profile = uuid.uuid4().hex
                root = Path(tmp)/("FloeSmoke-"+profile)
                server.calls = []
                server.release = root/"release"
                for stage in (label,label+"-reopen"):
                    env=dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                        FLOE_TEST_IMAGES=str(images),FLOE_TEST_EFFORT=stage,FLOE_TEST_EFFORT_PORT=str(server.server_port))
                    try:
                        child=subprocess.run([app,"--smoke-test"],env=env,cwd=tmp,timeout=65)
                        if (root/"failure.log").exists():
                            raise SystemExit((root/"failure.log").read_text())
                        assert child.returncode==0
                    finally:
                        if (root/"effort.log").exists():
                            print((root/"effort.log").read_text(),end="")
                            (root/"effort.log").unlink()
                        print("observed",stage,server.calls)
                assert server.calls==[("chat","none"),("chat","xhigh"),("chat","xhigh"),("anthropic","max"),
                    ("responses","high"),("responses","high"),("chat","omitted"),("responses","omitted"),("responses","omitted"),("chat","omitted")]
                with sqlite3.connect(root/"desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                    assert not db.execute("PRAGMA foreign_key_check").fetchall()
                    assert not db.execute("SELECT * FROM pending_effort").fetchall()
                    assert db.execute("SELECT count(*) FROM preferences WHERE k LIKE 'key/%'").fetchone()==(0,)
                db.close()
                print("PASS",label,"protocol mapping, omitted automatic, SQLite, no credentials")
    finally:
        server.shutdown()
