# SPDX-License-Identifier: MPL-2.0
"""Open repeated scheduled runs by identity against a controlled loopback provider."""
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
        assert label=="Weekly" and "Draft" not in text and "not submitted" not in text
        self.server.calls.append(label)
        response = ["First report","Second report"][len(self.server.calls)-1]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, reason in ((dict(content=response), None), ({}, "stop")):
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
                for step in ("run","reopen"):
                    stage = label+"-"+step
                    env = dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_SCHEDULE_RUNS=stage,FLOE_TEST_IMAGES=str(images),
                               FLOE_TEST_SCHEDULE_PORT=str(server.server_port))
                    result = subprocess.run([app,"--smoke-test"],env=env,cwd=tmp,timeout=90)
                    log = root/(stage+".log")
                    if log.exists():
                        print(log.read_text(),end="")
                    if (root/"failure.log").exists():
                        raise SystemExit((root/"failure.log").read_text())
                    assert result.returncode == 0 and log.exists(), stage
                    assert server.calls == ["Weekly","Weekly"], server.calls
                    print("PASS",stage,"explicit requests, no replay",server.calls)
                    with sqlite3.connect(root/"desktop.sqlite") as db:
                        assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                        assert not db.execute("PRAGMA foreign_key_check").fetchall()
                        assert db.execute("SELECT count(*) FROM device_runs").fetchone()==(3,)
                        assert db.execute("SELECT state,count(*) FROM schedule_runs GROUP BY state ORDER BY state").fetchall()==[("completed",2),("skipped",1)]
                        assert db.execute("SELECT count(*) FROM threads").fetchone()==(2,)
                    db.close()
                    print("PASS",stage,"SQLite count and integrity")
    finally:
        server.shutdown()
