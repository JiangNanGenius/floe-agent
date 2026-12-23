# SPDX-License-Identifier: MPL-2.0
"""Fail one manual run, reopen to edit, explicitly submit, reopen again. Loopback only."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json, os, sqlite3, subprocess, sys, tempfile, threading, uuid

class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        prompt = [m["content"] for m in messages if m["role"] == "user"][-1]
        if isinstance(prompt, list):
            prompt = prompt[0]["text"]
        self.server.calls.append(prompt.splitlines()[0])
        if prompt.startswith("Review the project notes."):
            self.send_error(400, "Synthetic rejection")
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta,reason in ((dict(content="Friday"),None),({},"stop")):
            data = dict(id="fixture",object="chat.completion.chunk",created=1,model="fixture",
                        choices=[dict(index=0,delta=delta,finish_reason=reason)])
            self.wfile.write(("data: "+json.dumps(data)+"\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")

app,images = [Path(x).resolve() for x in sys.argv[1:]]
images.mkdir(parents=True,exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1",0),Model) as server:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        for label in ["zh-wide", "zh-compact", "en-compact"]:
            with tempfile.TemporaryDirectory() as tmp:
                profile = uuid.uuid4().hex
                root = Path(tmp)/("FloeSmoke-"+profile)
                server.calls = []
                expected = ["Review the project notes.", "List only the missing dates."]
                for step,count in [("fail",1),("edit",2),("success",2)]:
                    stage = label+"-"+step
                    env = dict(os.environ, TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_FAILED_PROMPT=stage,FLOE_TEST_IMAGES=str(images),
                               FLOE_TEST_PROMPT_PORT=str(server.server_port))
                    result = subprocess.run([app,"--smoke-test"],env=env,cwd=tmp,timeout=45)
                    log = root/(stage+".log")
                    if log.exists():print(log.read_text(),end="")
                    if (root/"failure.log").exists():raise SystemExit((root/"failure.log").read_text())
                    assert result.returncode == 0 and log.exists() and server.calls == expected[:count],stage
                    print("PASS",stage,"explicit submissions",count)
                    with sqlite3.connect(root/"desktop.sqlite") as db:
                        assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                        assert not db.execute("PRAGMA foreign_key_check").fetchall()
                        assert all("Review the project notes" not in str(r) for r in db.execute("SELECT * FROM local_prompt_sources"))
                    db.close()
                print("PASS",label,"storage and receipts")
    finally:
        server.shutdown()
