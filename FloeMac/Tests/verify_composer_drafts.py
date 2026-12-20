# SPDX-License-Identifier: MPL-2.0
"""Verify native draft persistence and AppKit editing in isolated Mac profiles."""

from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import plistlib
import subprocess
import sys
from threading import Thread

from verify_workbench_performance import StreamingFixture


def main(app, evidence):
    evidence.mkdir(parents=True)
    contents = app / "Contents"
    binary = contents / "MacOS" / plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleExecutable"]

    def run(test, checks, *extra):
        report = evidence / f"{test}.json"
        with (evidence / f"{test}.log").open("wb") as log:
            subprocess.run([str(binary), f"--{test}-only", "--unified-smoke-report", str(report), *extra],
                           stdout=log, stderr=subprocess.STDOUT, check=True, timeout=60)
        data = json.loads(report.read_bytes())
        print(test, data)
        for key in checks:
            assert data.get(key) is True, key

    run("draft-storage", ["legacyAndAttachments", "capacityAndRecovery", "corruptEntryIsolation"])
    with ThreadingHTTPServer(("127.0.0.1", 0), StreamingFixture) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            run("composer-paste", ["multilineRetained", "unbrokenRetained", "nearDraftLimitRetained",
                                   "savedCompleteDraft", "editingAndExpansion", "commandReturnSent"],
                "--project-task-fixture", f"http://127.0.0.1:{server.server_port}/v1")
        finally:
            server.shutdown()


if __name__ == "__main__":
    main(*(Path(value) for value in sys.argv[1:]))
