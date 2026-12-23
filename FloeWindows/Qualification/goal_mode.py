# SPDX-License-Identifier: MPL-2.0
"""Exercise local goals and reviews across four desktop processes. Synthetic loopback only."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json, os, sqlite3, subprocess, sys, tempfile, threading, uuid

class Model(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        assert b"Unsent draft only" not in body and b"private fixture" not in body
        j = json.loads(body)
        messages = j["messages"]
        offered = {t["function"]["name"].replace("_","."):t["function"]["name"] for t in j["tools"]}
        user = [m["content"] for m in messages if m["role"]=="user"][-1]
        if isinstance(user,list): user=user[0]["text"]
        key = user.splitlines()[0]
        calls = []
        assert "Create result.txt" in user and "Only B" not in user
        if key.startswith("Read-only check."):
            assert set(offered)=={"workspace.readFile"} and "Contents match" in user
            if messages[-1]["role"]!="tool":
                calls=[("read",offered["workspace.readFile"],dict(path="result.txt"))]
            else:
                assert "only once" in messages[-1]["content"]
            text="Read result.txt: only once"
        else:
            assert key.startswith(("先检查现状","Inspect current progress"))
            if messages[-1]["role"]!="tool":
                calls=[("write",offered["workspace.createFile"],dict(path="result.txt",content="only once"))]
            text="All objectives completed"
        self.server.seen.append((key,len(calls)))
        self.send_response(200)
        self.send_header("Content-Type","text/event-stream")
        self.end_headers()
        delta = dict(tool_calls=[dict(index=0,id=i,type="function",function=dict(name=n,arguments=json.dumps(a)))
                                 for i,n,a in calls]) if calls else dict(content=text)
        for d,end in ((delta,None),({},"tool_calls" if calls else "stop")):
            data=dict(id="fixture",object="chat.completion.chunk",created=1,model="fixture",
                      choices=[dict(index=0,delta=d,finish_reason=end)])
            self.wfile.write(("data: "+json.dumps(data)+"\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")

app,images=[Path(x).resolve() for x in sys.argv[1:]]
images.mkdir(parents=True,exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1",0),Model) as server,tempfile.TemporaryDirectory() as tmp:
    server.seen=[]
    profile=uuid.uuid4().hex
    root=Path(tmp)/("FloeSmoke-"+profile)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        for stage,count in (("create",1),("resume",5),("accept",5),("reopen",5)):
            env=dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                     FLOE_TEST_IMAGES=str(images),FLOE_TEST_GOAL_STAGE=stage,FLOE_TEST_GOAL_PORT=str(server.server_port))
            result=subprocess.run([app,"--smoke-test"],cwd=tmp,env=env,timeout=45)
            log=root/(stage+".log")
            if log.exists():print(log.read_text(),end="")
            if (root/"failure.log").exists():raise SystemExit((root/"failure.log").read_text())
            assert result.returncode==0 and log.exists() and len(server.seen)==count,(stage,server.seen)
            print("PASS",stage,"model call count",count)
        with sqlite3.connect(root/"desktop.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
            assert db.execute("SELECT state FROM local_goals").fetchall()==[("stopped",)]
            assert db.execute("SELECT count(*) FROM messages WHERE content LIKE '%Unsent draft only%'").fetchone()==(0,)
            assert not (root/"Project-B"/"result.txt").exists()
            print("PASS receipts, private draft, second project and SQLite integrity")
    finally:
        server.shutdown()
