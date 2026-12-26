"""Launch the real Windows app on an isolated profile against a loopback SSE fixture."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Fixture(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if self.path != "/v1/chat/completions" or not 0 < length <= 1024 * 1024:
            self.send_error(400)
            return
        payload = json.loads(self.rfile.read(length))
        if getattr(self.server, "long_results", None) is not None and payload.get("model") == "fixture-long":
            state = self.server.long_results
            try:
                if state.failed or not payload.get("stream"):
                    raise ValueError("invalid smoke stream")
                delta, reason = state.step(payload)
            except Exception as error:
                # Keep only the stage and assertion location, never a payload.
                frame = error.__traceback__
                while frame.tb_next and frame.tb_next.tb_next:
                    frame = frame.tb_next
                print("Long result fixture rejected", len(state.complete), len(state.calls),
                      type(error).__name__, frame.tb_lineno, flush=True)
                state.failed = True
                self.send_error(422)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.end_headers()
            for d, r in ((delta, None), ({}, reason)):
                chunk = dict(id="chatcmpl-1", object="chat.completion.chunk", created=1, model="fixture-long",
                             choices=[dict(index=0, delta=d, finish_reason=r)])
                self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
            self.wfile.write(b"data: [DONE]\n\n")
            return
        if not payload.get("stream") or payload.get("model") != "fixture" or payload.get("tools"):
            self.send_error(422)
            return
        self.server.requests += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Connection", "close")
        self.end_headers()
        for part in ["Floe", " · ", "验证通过", None]:
            chunk = {"id": "chatcmpl-1", "model": "fixture", "created": 1700000000,
                     "object": "chat.completion.chunk",
                     "choices": [{"index": 0, "delta": {"content": part} if part else {},
                                  "finish_reason": None if part else "stop"}]}
            self.wfile.write(("data: " + json.dumps(chunk, ensure_ascii=False) + "\r\n\r\n").encode())
            self.wfile.flush()
            time.sleep(.08)
        self.wfile.write(b"data: [DONE]\n\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--ui-only", action="store_true")
    parser.add_argument("--task-console", action="store_true")
    parser.add_argument("--long-results", action="store_true")
    options = parser.parse_args()
    binary = options.app.resolve(strict=True)
    folder = options.evidence.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as httpd, tempfile.TemporaryDirectory() as tmp:
        httpd.requests = 0
        if options.long_results:
            if options.ui_only or options.task_console:
                raise SystemExit("Use the standard installed smoke profile")
            from long_results import LongResults
            httpd.long_results = LongResults()
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        env = dict(os.environ, FLOE_TEST_IMAGES=str(folder), TEMP=tmp, TMP=tmp, TMPDIR=tmp)
        env.pop("FLOE_TEST_LONG_RESULTS", None)
        if options.long_results:
            env["FLOE_TEST_LONG_RESULTS"] = "1"
        if not options.ui_only:
            env["FLOE_TEST_PORT"] = str(httpd.server_port)
        task_server = None
        if options.task_console:
            import sys
            sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Qualification"))
            from interop import Fixture as TaskModel

            class ConsoleModel(TaskModel):
                def do_POST(self):
                    if self.server.requests == 3:
                        self.server.requests = 0
                        self.server.second = True
                    super().do_POST()

            task_server = ThreadingHTTPServer(("127.0.0.1", 0), ConsoleModel)
            task_server.requests, task_server.second = 0, False
            threading.Thread(target=task_server.serve_forever, daemon=True).start()
            env["FLOE_TEST_TASK_PORT"] = str(task_server.server_port)
        if os.name == "nt":
            # The packaged app cannot depend on developer tools installed on the runner.
            env["PATH"] = os.pathsep.join(p for p in env["PATH"].split(os.pathsep)
                                          if not any(k in p.lower() for k in ("swift", "dotnet", "cargo")))
        proc = subprocess.Popen([str(binary), "--smoke-test"], cwd=tmp, env=env)
        try:
            code = proc.wait(timeout=160 if options.long_results else 90)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            httpd.shutdown()
            if task_server:
                task_server.shutdown()
                task_server.server_close()
        root = Path(tmp) / ("FloeSmoke-" + str(proc.pid))
        if (root / "failure.log").exists():
            raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
        if task_server:
            if not (root / "console-passed").exists() or not task_server.second or task_server.requests != 1:
                raise SystemExit("Task console scenarios incomplete")
            print("PASS task console, local draft isolation, answer, approval, result, stop and revoke")
        if code or httpd.requests != (0 if options.ui_only else 1):
            raise SystemExit(f"App smoke failed: exit={code}, provider requests={httpd.requests}")
        if options.long_results:
            httpd.long_results.verify(root)
        with sqlite3.connect((root / "desktop.sqlite").resolve(strict=True).as_uri()+"?mode=ro&immutable=1", uri=True) as db:
            if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise SystemExit("SQLite integrity check failed")
            if db.execute("SELECT count(*) FROM threads").fetchone()[0]:
                raise SystemExit("Deleted chat was restored")
        db.close()
        for name in ("welcome", "devices", "conversation"):
            if not (folder / f"{name}.png").read_bytes().startswith(b"\x89PNG"):
                raise SystemExit("Missing window evidence")
        print("Passed", binary.name, hashlib.sha256(binary.read_bytes()).hexdigest(),
              "UI, SQLite, remote paging and replay", "" if options.ui_only else "and Swift SSE")


if __name__ == "__main__":
    main()
