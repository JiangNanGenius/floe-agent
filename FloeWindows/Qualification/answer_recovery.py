# SPDX-License-Identifier: MPL-2.0
"""Real core against a loopback SSE fixture, synthetic profile, no desktop input."""
import json, os, sqlite3, subprocess, sys, tempfile, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = [m for m in body["messages"] if m["role"] != "system"]
        def text(m):
            value = m["content"]
            return value if isinstance(value, str) else value[0]["text"]
        index = len(self.server.calls)
        assert not any(x in json.dumps(body) for x in ("Unsent draft", "private fixture", "unsent.txt"))
        self.server.received += 1
        assert [m["role"] for m in messages] == (["user","assistant","user"] if index in (1,3) else ["user"])
        parts = [text(m) for m in messages]
        # The real adapter appends live state to the final user turn.
        marker = "\n\n[Floe runtime context; current app state, separate from the preceding user text or tool output]\n"
        parts[-1],_,clock = parts[-1].partition(marker)
        assert "Runtime clock at dispatch:" in clock
        self.server.calls.append((parts, bool(body.get("tools"))))
        if index == 6:
            self.send_error(400, "Synthetic failure")
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        if index == 1:
            time.sleep(1.8)
        answer = ["First part", "Second part", "Initial fragment", "Rest of answer", "Partial", "After stop", "", "After failure"][index]
        for delta,reason in [(dict(content=answer),None),({}, "length" if index == 0 else "stop")]:
            data = dict(id="fixture",object="chat.completion.chunk",created=1,model="fixture",
                        choices=[dict(index=0,delta=delta,finish_reason=reason)])
            self.wfile.write(("data: "+json.dumps(data)+"\n\n").encode())
            self.wfile.flush()
            if index == 2:
                # Unexpected EOF after the first visible delta.
                return
            if index == 4:
                time.sleep(3)
                return
        self.wfile.write(b"data: [DONE]\n\n")


app,images = [Path(x).resolve() for x in sys.argv[1:]]
images.mkdir(parents=True,exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1",0),Model) as server:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        for label in ["zh-wide","en-compact"]:
            with tempfile.TemporaryDirectory() as tmp:
                profile = uuid.uuid4().hex
                root = Path(tmp)/("FloeSmoke-"+profile)
                server.calls = []
                server.received = 0
                for step,count in [("cut",1),("resume",8),("done",8)]:
                    stage = label+"-"+step
                    env = dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_RECOVERY=stage,FLOE_TEST_IMAGES=str(images),
                               FLOE_TEST_RECOVERY_PORT=str(server.server_port))
                    result = subprocess.run([app,"--smoke-test"],env=env,cwd=tmp,timeout=55)
                    log = root/(stage+".log")
                    if log.exists():
                        print(log.read_text(),end="")
                    if (root/"failure.log").exists():
                        raise SystemExit((root/"failure.log").read_text())
                    assert result.returncode == 0 and log.exists() and len(server.calls)==server.received==count,stage
                    print("PASS",stage,"exact requests",count)
                    with sqlite3.connect(root/"desktop.sqlite") as db:
                        assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                        assert not db.execute("PRAGMA foreign_key_check").fetchall()
                        assert db.execute("SELECT count(*) FROM answer_recovery").fetchone()==(int(count==1),)
                        assert db.execute("SELECT count(*) FROM device_runs").fetchone()==(1 if count==1 else 4,)
                    db.close()
                requests = server.calls
                assert requests[0][0]==["Project outline"]
                assert requests[1][0][:2]==["Project outline","First part"]
                assert len(requests[1][0])==3 and requests[1][0][-1].startswith("Harness control:")
                assert requests[3][0][:2]==["Interrupted request","Initial fragment"]
                for i,request in [(4,"Stopped request"),(6,"Rejected request")]:
                    assert requests[i][0]==requests[i+1][0]==[request]
                assert all(not requests[i][1] for i in (1,3,5,7))
                print("PASS",label,"provider context, tool isolation and SQLite")
    finally:
        server.shutdown()
