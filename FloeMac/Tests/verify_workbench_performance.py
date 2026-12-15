# SPDX-License-Identifier: MPL-2.0
"""Measure Mac workbench updates during live model output, paste and task switching."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
from threading import Thread
from time import sleep


class StreamingFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        model = request["model"]
        prefixes = {"performance-history": "HISTORY", "performance-other": "OTHER", "draft-stream": "DRAFT"}
        if model not in prefixes:
            self.send_error(400)
            return
        prefix = prefixes[model]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(delta, reason=None):
            frame = {"id": model, "object": "chat.completion.chunk", "model": model,
                     "choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}
            self.wfile.write(("data: " + json.dumps(frame) + "\n\n").encode())
            self.wfile.flush()

        try:
            send({"role": "assistant", "content": prefix + "_BEGIN\n\n"})
            frame_count = 124 if model == "performance-history" else 80
            for index in range(frame_count):
                sleep(0.048)
                send({"content": f"Fixture paragraph **{index}**.\n\n"})
            send({"content": prefix + "_DONE"})
            send({}, "stop")
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            return


def main(app, evidence):
    evidence.mkdir(parents=True)
    contents = app / "Contents"
    binary = contents / "MacOS" / plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleExecutable"]
    with ThreadingHTTPServer(("127.0.0.1", 0), StreamingFixture) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        report = evidence / "app.json"
        command = [str(binary), "--workbench-performance-only", "--project-task-fixture",
                   f"http://127.0.0.1:{server.server_port}/v1", "--unified-smoke-report", str(report)]
        try:
            with (evidence / "app.log").open("wb") as log:
                subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=70)
        finally:
            server.shutdown()
    result = json.loads(report.read_bytes())
    print(json.dumps(result, indent=2))
    assert result.get("historyRows") == 602 and result.get("streamUpdates", 0) >= 32, result
    assert result.get("renderedUpdates", 0) >= result["streamUpdates"] - 3, result
    assert result["workspaceChangesDuringStream"] == 0, result
    assert len(result["switchSeconds"]) == 12 and result["switchMainP95Seconds"] > 0, result
    assert result["mathOK"] and result["displayOK"], result
    if os.getenv("FLOE_SMOKE_SOURCE_INDEX") == "1":
        assert result["indexed"] >= 600 and result["indexOverlap"], result
    assert 0 < result["visibleReturnSeconds"] <= result["returnSeconds"] <= result["editableReturnSeconds"], result
    assert result["tenOwners"] and result["restoredPosition"], result
    assert result["layoutOK"] and result["groupingOK"] and result["selectionOK"] and result["latestWins"], result
    for size in (900_000, 2 * 1_048_576, 8 * 1_048_576):
        edit = result["editing"][str(size)]
        assert edit["intact"] and edit["saved"] and edit["rootReads"] == 0, edit
    for key in ("reopenedAndSwitched", "pasteRetained", "newTaskOpened", "draftIsolated", "returnedToActiveStream", "independentRepliesSaved"):
        assert result.get(key) is True, key


if __name__ == "__main__":
    main(*(Path(value) for value in sys.argv[1:]))
