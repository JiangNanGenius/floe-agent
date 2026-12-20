# SPDX-License-Identifier: MPL-2.0
"""Use a Debug Mac app, two synthetic identities, and real local Iroh connections."""

import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys

from verify_basic_approval import main as verify_approval


def main(app: Path, evidence: Path) -> None:
    contents = app / "Contents"
    executable = plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleExecutable"]
    binary = contents / "MacOS" / executable
    evidence.mkdir(parents=True, exist_ok=False)
    os.environ["FLOE_SMOKE_PAIRED_CONTROL"] = "1"
    report = evidence / "cross-task.json"
    with (evidence / "cross-task.log").open("wb") as log:
        subprocess.run(
            [str(binary), "--cross-task-approval-only", "--unified-smoke-report", str(report)],
            check=True, timeout=70, stdout=log, stderr=subprocess.STDOUT,
        )
    checks = json.loads(report.read_bytes())
    for key in ("linkedToTurn", "defaultOff", "invalidGrantRejected", "localDenied", "noHistoryGrant",
                "rememberedTaskOnly", "remoteOnlyOnce", "remoteOutput", "revoked", "selectionUnchanged",
                "settled", "staleLocalRejected"):
        assert checks.get(key) is True, (key, checks)
    print("Cross-task approval, host isolation and revocation passed.")
    verify_approval(app, evidence / "question-and-shell")


if __name__ == "__main__":
    main(*(Path(value) for value in sys.argv[1:]))
