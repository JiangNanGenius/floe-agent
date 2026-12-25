# SPDX-License-Identifier: MPL-2.0
"""Exercise the Windows composer with a local-only, controlled SSE provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import office_fixtures
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        entries = [m["content"] for m in request["messages"] if m["role"] == "user"]
        last = entries[-1]
        if isinstance(last, list):
            last = last[0]["text"]
        scenario = last.splitlines()[0]
        self.server.seen.append(scenario)
        studio = self.server.root / "Studio"

        def pause(label):
            (studio / (label + "-ready")).touch()
            for _ in range(500):
                if (studio / "release").exists() and label == "first":
                    return
                if label.startswith("scratch-") and (studio / (label + "-finish")).exists():
                    return
                if self.server.finished.wait(.02):
                    return

        calls = None
        tools_offered = [x["function"]["name"] for x in request.get("tools", [])]
        if scenario in {"scratch-stop", "scratch-fail", "scratch-retry", "scratch-save", "scratch-leave", "scratch-read"}:
            assert request["store"] is False and self.headers["Cache-Control"] == "no-store"
            assert set(tools_offered) == {"web_fetch"}
            assert len(entries) == len(request["messages"]) == 1
            assert last == scenario
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()

            def chunk(text, reason=None):
                data = dict(id="fixture", object="chat.completion.chunk", created=1, model="fixture",
                            choices=[dict(index=0, delta=dict(content=text), finish_reason=reason)])
                self.wfile.write(("data: " + json.dumps(data) + "\n\n").encode())
                self.wfile.flush()
            chunk("".join("Reading line %d\n" % i for i in range(100)) if scenario == "scratch-read" else "Partial ")
            pause(scenario)
            if scenario in ("scratch-fail", "scratch-retry", "scratch-stop", "scratch-leave"):
                return  # EOF without a provider terminator
            chunk("settled", "stop")
            self.wfile.write(b"data: [DONE]\n\n")
            return
        if scenario in {"scratch-blocked", "scratch-preview", "scratch-keep"}:
            assert request["store"] is False and self.headers["Cache-Control"] == "no-store"
            assert len(entries) == len(request["messages"]) == 1
            assert set(tools_offered) == {"web_fetch"}
            assert "attachment-snapshot" not in last and "keep.txt" not in last
            if scenario == "scratch-blocked":
                pause("scratch")
                return
            result = "temporary content" if scenario == "scratch-preview" else "retained content"
        elif scenario == "subtask-review":
            assert len(entries) == 1 and not tools_offered
            result = "child-only result"
        elif scenario == "delegate-review":
            assert "delegate" in tools_offered
            if request["messages"][-1]["role"] == "tool":
                receipt = json.JSONDecoder().raw_decode(request["messages"][-1]["content"])[0]
                assert receipt["status"] == "ok" and receipt["result"] == "child-only result"
                result = "combined result"
            else:
                calls = [{"index": 0, "id": "child1", "type": "function", "function": {
                    "name": "delegate", "arguments": json.dumps({"task":"subtask-review"})}}]
        elif scenario in {"local-deny", "local-allow", "local-auto"}:
            create = next(name for name in tools_offered if name.replace("_", ".") == "workspace.createFile")
            if request["messages"][-1]["role"] == "tool":
                result = "review complete"
            else:
                calls = [{"index": 0, "id": scenario, "type": "function", "function": {
                    "name": create, "arguments": json.dumps({
                        "path": scenario + ".txt", "content": "approved text"})}}]
        elif scenario == "calendar":
            assert "delegate" not in tools_offered
            result = "schedule completed"
        elif scenario == "choices":
            assert "delegate" not in tools_offered
            tools = [m["content"] for m in request["messages"] if m["role"] == "tool"]
            if not tools:
                spec = {"questions": [
                    {"question": "Format?", "options": [{"id": "a", "label": "PDF"}, {"id": "b", "label": "Text"}]},
                    {"question": "Include?", "options": [{"id": "a", "label": "Summary"}, {"id": "b", "label": "Details"},
                     {"id": "c", "label": "Appendix"}], "selection": "multiple", "allowsFreeText": True},
                ]}
                calls = [{"index": 0, "id": "q1", "type": "function", "function": {
                    "name": "user.ask", "arguments": json.dumps(spec)}}]
            else:
                assert len(tools) == 1 and all(x in tools[0] for x in ["Text", "Summary", "Appendix", "short"])
                assert all(x not in tools[0] for x in ["PDF", "Details"])
                result = "answers verified"
        elif scenario == "first":
            assert "attachment-snapshot" in last and "must-not-appear" not in last
            pause("first")
            result = "first result"
        elif scenario == "queue-interrupt":
            pause("interrupt")
            return
        elif scenario == "queued":
            # The provider appends live context only at dispatch. The saved payload is checked separately.
            marker = "\n\n[Floe runtime context; current app state, separate from the preceding user text or tool output]\n"
            body, _, _ = last.replace("\r\n", "\n").partition(marker)
            assert body == "queued\nsecond line" and "attachment-snapshot" not in last
            result = "queued result"
        elif scenario == "steer-start":
            (studio / "steer-ready").touch()
            time.sleep(.85)
            result = "initial"
        elif scenario == "change direction":
            result = "steered result"
        elif scenario == "stop-start":
            pause("stop")
            return
        else:
            raise ValueError("Unexpected prompt")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        response = (dict(tool_calls=calls), "tool_calls") if calls else (dict(content=result), "stop")
        for delta, finish in ((response[0], None), ({}, response[1])):
            chunk = dict(id="fixture", object="chat.completion.chunk", created=1, model="fixture",
                         choices=[dict(index=0, delta=delta, finish_reason=finish)])
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


def main():
    app, images = [Path(x).resolve() for x in sys.argv[1:]]
    images.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
        office = Path(tmp) / "Office"
        originals = office_fixtures.build(office)
        server.finished = threading.Event()
        server.seen = []
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp,
                   FLOE_TEST_FLOW_PORT=str(server.server_port), FLOE_TEST_IMAGES=str(images))
        child = subprocess.Popen([app, "--smoke-test"], env=env, cwd=tmp)
        root = server.root = Path(tmp) / ("FloeSmoke-" + str(child.pid))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            code = child.wait(timeout=90)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            server.finished.set()
            server.shutdown()
        if (root / "failure.log").exists():
            print("Synthetic prompts",server.seen)
            raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
        assert code == 0
        office_fixtures.verify(office, originals)
        print((root / "workflow-passed").read_text(encoding="utf-8"), end="")
        assert server.seen == ["first", "queued", "steer-start", "change direction", "stop-start", "choices", "choices",
                               "calendar", "delegate-review", "subtask-review", "delegate-review",
                               "scratch-preview", "scratch-blocked", "scratch-keep",
                               "scratch-read", "scratch-stop", "scratch-fail", "scratch-retry", "scratch-leave", "scratch-save",
                               "local-deny", "local-deny", "local-allow", "local-allow", "local-auto", "local-auto", "queue-interrupt"], server.seen
        with sqlite3.connect(root / "desktop.sqlite") as db:
            data = "\n".join(db.iterdump())
            for transient in ("scratch-preview", "scratch-blocked", "temporary content",
                              "scratch-read", "scratch-stop", "scratch-fail", "scratch-retry", "scratch-leave",
                              "Reading line", "private next", "next while reading"):
                assert transient not in data
            assert db.execute("SELECT COUNT(*) FROM messages WHERE content='retained content'").fetchone() == (1,)
            assert db.execute("SELECT COUNT(*) FROM messages WHERE content IN ('scratch-save', 'Partial settled')").fetchone() == (2,)
            print("PASS SQLite contains only explicitly kept temporary messages")
            assert db.execute("SELECT preview FROM pending_inputs").fetchall() == [("after cancellation",)]
        db.close()
        print("PASS only expected model calls and surviving unsent input")


if __name__ == "__main__":
    main()
