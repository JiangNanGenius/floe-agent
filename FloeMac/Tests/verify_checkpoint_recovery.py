from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Event, Thread
import json
import plistlib
import subprocess
import sys
import time

app, directory = map(Path, sys.argv[1:3])
mode = sys.argv[3]
assert mode in ("provider", "approval", "dispatched", "rebind")
rebind = mode == "rebind"
if rebind:
    mode = "provider"
executable = app / "Contents/MacOS" / plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleExecutable"]
directory.mkdir(parents=True, exist_ok=True)
held = Event()
release = Event()
calls = []
errors = []

def key(name):
    return name.lower().replace(".", "").replace("_", "")

class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        try:
            self.respond()
        except (AssertionError, KeyError, IndexError) as exc:
            errors.append(str(exc))
            self.send_error(400)

    def respond(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["model"] == ("replacement-fixture" if rebind and len(calls) == 3 else "recovery-fixture"), body["model"]
        tools = {key(x["function"]["name"]): x["function"]["name"] for x in body.get("tools", [])}
        msgs = body["messages"]
        results = {x.get("tool_call_id"): x.get("content", "") for x in msgs if x["role"] == "tool"}
        stage = len(calls)
        calls.append((stage, sorted(results), [x["role"] for x in msgs]))
        target = "execshell" if mode == "dispatched" else "workspacecreatefile"
        if stage == 0:
            tool, call_id, args = tools["toolssearch"], "cold-discovery", {"query": "exec.shell" if mode == "dispatched" else "workspace.createFile"}
        elif stage == 1:
            assert "cold-discovery" in results, results
            tool, call_id = tools[target], "cold-action"
            args = ({"command": "printf 'Cold fixture.\\n' > cold-proof.txt; /bin/sleep 8", "access": "workspace", "timeoutSeconds": 9}
                    if mode == "dispatched" else {"path": "cold-proof.txt", "content": "Cold fixture.\n"})
        elif stage == 2 and mode == "provider":
            assert "cold-action" in results, results
            held.set()
            if rebind:
                self.send_error(400, "Synthetic model failure")
                return
            release.wait(timeout=24)
            return
        else:
            if mode == "dispatched":
                assert stage == 2 and target not in tools, (stage, tools)
                assert any(any(marker in str(x.get("content", "")) for marker in ("Review the interrupted round", "核对上一个中断回合"))
                           for x in msgs if x["role"] == "user"), [x["role"] for x in msgs]
            else:
                assert stage == (3 if mode == "provider" else 2), stage
                if rebind:
                    # Rebinding to a different provider projects receipts as
                    # untrusted user data, never foreign tool calls or system text.
                    history = str(next(x["content"] for x in msgs if x["role"] == "user"))
                    assert not results and "Historical tool results from this task" in history, history
                    assert "cold-proof.txt" in history and "workspacecreatefile" in key(history), history
                    assert all("Historical tool results from this task" not in str(x["content"])
                               for x in msgs if x["role"] == "system")
                else:
                    assert "cold-action" in results, results
                assert sum(m["role"] == "user" for m in msgs) == 1, calls
            tool = None
        if tool:
            delta = {"role": "assistant", "tool_calls": [{"index": 0, "id": call_id, "type": "function",
                     "function": {"name": tool, "arguments": json.dumps(args)}}]}
        else:
            delta = {"role": "assistant", "content": "Cold recovery verified."}
        chunks = [{"id": "cold", "choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
                  {"id": "cold", "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls" if tool else "stop"}]}]
        data = ("".join("data: " + json.dumps(x) + "\n\n" for x in chunks) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    args = [str(executable), "--cold-recovery-only", "--cold-" + mode, "--project-task-fixture",
            f"http://127.0.0.1:{server.server_port}/v1", "--unified-smoke-report"]
    before, after = directory / "before.json", directory / "after.json"
    if rebind:
        args.insert(1, "--rebind-after-failure")
    try:
        with (directory / "before.log").open("wb") as log:
            process = subprocess.Popen(args + [str(before)], stdout=log, stderr=subprocess.STDOUT)
            try:
                until = time.monotonic() + 22
                while not before.exists() and process.poll() is None and time.monotonic() < until:
                    time.sleep(0.05)
                seeded = json.loads(before.read_bytes()) if before.exists() else {}
                assert seeded.get("parked") is True and seeded["pid"] == process.pid, seeded
                assert seeded["fileExists"] == (mode != "approval"), seeded
                if mode == "provider":
                    assert held.wait(timeout=8), calls
                assert process.poll() is None
            finally:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=10)
                release.set()
        with (directory / "after.log").open("wb") as log:
            subprocess.run(args + [str(after), "--workbench-reopen"], stdout=log, stderr=subprocess.STDOUT, check=True, timeout=30)
        completed = json.loads(after.read_bytes())
        print(mode, completed)
        assert not errors, errors
        assert completed["originalRunID"] == seeded["runID"], completed
        assert completed["state"] == "completed" and completed["finished"] and completed["activeBranchCorrect"], completed
        assert completed["file"] == "Cold fixture.\n", completed
        assert completed["freshDecision"] == (mode == "approval"), completed
        if mode != "approval":
            assert completed["unchangedExistingFile"], completed
        assert len(calls) == (4 if mode == "provider" else 3), calls
    finally:
        (directory / "fixture-calls.json").write_text(json.dumps({"calls": calls, "errors": errors}, indent=2))
