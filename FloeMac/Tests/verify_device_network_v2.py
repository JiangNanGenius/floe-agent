# SPDX-License-Identifier: MPL-2.0
"""Isolated Mac agent and an actual Swift Device Link client. Local model only."""
import json
from http.server import ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
from threading import Thread

from verify_basic_approval import ApprovalFixture


class NetworkFixture(ApprovalFixture):
    def response(self, request):
        messages = request["messages"]
        if any("Create only a task title" in str(m.get("content")) for m in messages if m["role"] == "system"):
            return {"content": "Synthetic"}, "stop"
        if "QA-LOCAL-CONTINUATION" in str(messages):
            return {"content": "Local continuation only."}, "stop"
        write = "QA-WRITE" in str(messages)
        revoked = "QA-WRITE-REVOKE" in str(messages)
        results = {m["tool_call_id"]: m.get("content", "") for m in messages if m["role"] == "tool"}
        names = {self.normalized(entry["function"]["name"]): entry["function"]["name"]
                 for entry in request.get("tools", [])}
        assert not any(n.startswith(("exec", "memory", "delegate", "browser", "computer")) for n in names)
        if not write:
            assert not any(n.startswith("workspace") for n in names)
        if not write:
            if "deniedRead" not in results:
                return {"tool_calls":[{"index":0, "id":"deniedRead", "type":"function", "function":{
                    "name":"workspace.readFile","arguments":json.dumps({"path":"readme.txt"})}}]}, "tool_calls"
            assert "synthetic" not in results["deniedRead"].lower()
            self.reviews.append("unavailableRead")
        step = "write" if write else "choice"
        if step in results:
            if not write:
                assert "report" in results["choice"]
            return {"content": "Synthetic complete."}, "stop"
        name = "workspace.createFile" if write else "user.ask"
        args = {"path": "revoked.txt" if revoked else "answer.txt", "content": "allowed"} if write else {
            "waitPolicy": "required", "questions": [{"question": "Which output?", "selection": "single",
            "options": [{"id": "report", "label": "Report"}, {"id": "notes", "label": "Notes"}]}]}
        actual = names.get(self.normalized(name))
        if not actual:
            step = "find-" + step
            assert step not in results and "toolssearch" in names, (step, list(names))
            actual, args = names["toolssearch"], {"query": name}
        return {"tool_calls": [{"index": 0, "id": step, "type": "function",
                 "function": {"name": actual, "arguments": json.dumps(args)}}]}, "tool_calls"


def main(app, out):
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    fixture = NetworkFixture()
    with ThreadingHTTPServer(("127.0.0.1", 0), fixture.handler()) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            with (out / "app.log").open("wb") as log:
                subprocess.run([str(app / "Contents/MacOS/Floe Agent"), "--network-v2-only",
                                "--project-task-fixture", f"http://127.0.0.1:{server.server_port}/v1",
                                "--unified-smoke-report", str(out / "app.json")],
                               check=True, timeout=105, stdout=log, stderr=subprocess.STDOUT)
        finally:
            server.shutdown()
    checks = json.loads((out / "app.json").read_text())
    required = {"defaultDenied", "settings", "answer", "readDenied", "noWrite", "approval", "created", "file", "linkDenied"}
    required.update(group + check for group in ["text", "files"] for check in
                    ["Receipt", "Duplicate", "NoGlobal", "Terminal", "Result", "Revoked", "Unselected"])
    required.update({"noPersistentGrants", "rememberDenied", "localContinued", "localRunPrivate",
                     "activeRevoked", "grantRotated", "staleControlDenied", "staleReceiptDenied",
                     "revokedNotWritten", "replacementDenied", "replacementReceiptDenied"})
    required.update("follow" + check for check in [
        "Capability", "NoFiles", "Hidden", "Receipt", "Replay", "Quote", "Pause", "Increment",
        "Stop", "Once", "Unmodified"])
    if "unavailableRead" not in fixture.reviews:
        raise RuntimeError("Model did not receive the expected refusal for the unavailable read")
    if not required.issubset(checks) or not all(value is True for value in checks.values()) or fixture.errors:
        raise RuntimeError((checks, fixture.errors))
    print(f"{len(checks)} native network checks passed")


if __name__ == "__main__":
    main(*(Path(value).resolve() for value in sys.argv[1:]))
