# SPDX-License-Identifier: MPL-2.0
"""Exercise proposals and receipts across four desktop processes. Synthetic loopback only."""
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
        if key == "Create a plan for A":
            assert "workspace.createFile" not in offered
            count = sum(t["role"]=="tool" for t in messages)
            if count < 2:
                name = offered["plan.submit"]
                args = dict(plan="Discarded earlier proposal" if count==0 else "Write result.txt in A")
                calls=[("plan"+str(count), name,args)]
            text="Ready for review"
        else:
            assert key=="Execute the confirmed plan."
            assert b"Write result.txt in A" in body and b"Discarded earlier proposal" not in body
            assert b"Only B" not in body
            if messages[-1]["role"]!="tool":
                calls=[("write",offered["workspace.createFile"],dict(path="result.txt",content="only once"))]
            text="executed"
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
        for stage,count in (("create",3),("confirm",3),("retry",5),("reopen",5)):
            env=dict(os.environ,TEMP=tmp,TMP=tmp,TMPDIR=tmp,FLOE_TEST_DRAFT_ID=profile,
                     FLOE_TEST_IMAGES=str(images),FLOE_TEST_PLAN_STAGE=stage,FLOE_TEST_PLAN_PORT=str(server.server_port))
            result=subprocess.run([app,"--smoke-test"],cwd=tmp,env=env,timeout=45)
            log=root/(stage+".log")
            if log.exists():print(log.read_text(),end="")
            if (root/"failure.log").exists():raise SystemExit((root/"failure.log").read_text())
            assert result.returncode==0 and log.exists() and len(server.seen)==count,(stage,server.seen)
            print("PASS",stage,"model call count",count)
        with sqlite3.connect(root/"desktop.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
            assert db.execute("SELECT state FROM plan_reviews ORDER BY proposal").fetchall()==[("superseded",),("completed",),("interrupted",)]
            assert db.execute("SELECT count(*) FROM messages WHERE content LIKE '%Unsent draft only%'").fetchone()==(0,)
            assert not (root/"Project-B"/"result.txt").exists()
            print("PASS receipts, private draft, second project and SQLite integrity")
    finally:
        server.shutdown()
