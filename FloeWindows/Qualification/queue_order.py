# SPDX-License-Identifier: MPL-2.0
"""Exercise the queue menu and real delivery against a controlled loopback provider."""
import json, os, sqlite3, subprocess, sys, tempfile, threading, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        users = [m["content"] for m in request["messages"] if m["role"] == "user"]
        text = users[-1]
        if isinstance(text, list):
            text = text[0]["text"]
        label = text.splitlines()[0]
        assert label in ("Start", "Bravo", "Alpha", "Charlie", "Pause")
        assert ("Attachment contents" in text) == (label == "Bravo")
        assert "Draft" not in text and "Keep draft" not in text
        self.server.calls.append(label)
        if label in ("Start", "Bravo", "Pause"):
            gate = self.server.gate
            root = self.server.project
            (root / (label + "-ready")).touch()
            for _ in range(2400):
                if gate.wait(.025):
                    return
                if (root / (label + "-go")).exists():
                    break
            else:
                raise TimeoutError(label)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, reason in ((dict(content="Received"), None), ({}, "stop")):
            data = dict(id="fixture",object="chat.completion.chunk",created=1,model="fixture",
                        choices=[dict(index=0,delta=delta,finish_reason=reason)])
            self.wfile.write(("data: "+json.dumps(data)+"\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


app, images = [Path(x).resolve() for x in sys.argv[1:]]
images.mkdir(parents=True,exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1",0),Model) as server:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        for label in ("zh-wide","en-compact"):
            with tempfile.TemporaryDirectory() as tmp:
                profile = uuid.uuid4().hex
                root = Path(tmp)/("FloeSmoke-"+profile)
                server.calls = []
                server.project = root/"Studio"
                server.gate = threading.Event()
                for step in ("order","reopen"):
                    stage = label+"-"+step
                    env = dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_QUEUE_ORDER=stage,FLOE_TEST_IMAGES=str(images),
                               FLOE_TEST_QUEUE_PORT=str(server.server_port))
                    try:
                        result = subprocess.run([app,"--smoke-test"],env=env,cwd=tmp,timeout=90)
                    finally:
                        server.gate.set()
                    log = root/(stage+".log")
                    if log.exists():
                        print(log.read_text(),end="")
                    if (root/"failure.log").exists():
                        raise SystemExit((root/"failure.log").read_text())
                    assert result.returncode == 0 and log.exists(), stage
                    assert server.calls == ["Start","Bravo","Charlie","Alpha","Pause"], server.calls
                    print("PASS",stage,"observed order, no replay",server.calls)
                    with sqlite3.connect(root/"desktop.sqlite") as db:
                        assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                        assert not db.execute("PRAGMA foreign_key_check").fetchall()
                        assert db.execute("SELECT count(*) FROM device_runs").fetchone()==(5,)
                        assert db.execute("SELECT preview FROM pending_inputs ORDER BY position").fetchall()==[("Three",),("One",),("Two",)]
                    db.close()
                    print("PASS",stage,"SQLite order and integrity")
    finally:
        server.shutdown()
