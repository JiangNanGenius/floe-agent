# SPDX-License-Identifier: MPL-2.0
"""Verify the unified OTA Debug app with a synthetic peer over real Device Link."""
import json
from pathlib import Path
import subprocess
import sys


def main(app, directory):
    directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    report = directory / "app.json"
    command = [str(app / "Contents/MacOS/Floe Agent"), "--paired-quote-drafts-only",
               "--unified-smoke-report", str(report)]
    with (directory / "app.log").open("wb") as log:
        subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=100)
    checks = json.loads(report.read_bytes())
    required = {"defaultDenied", "independent", "projectFence", "settings", "open", "listedOnce", "pause",
                "pausedScan", "proactive", "retrieved", "revokeRule", "preview", "denied", "rotated",
                "newGrantEmpty", "staleRowRejected", "pendingBlocked", "manualPendingBlocked",
                "pendingLocalPreview", "noRemotePreview", "remoteConfirmed"}
    if not required.issubset(checks) or not all(value is True for value in checks.values()):
        raise RuntimeError(checks)
    print(f"{len(checks)} native quote checks passed")


if __name__ == "__main__":
    main(*(Path(a).resolve() for a in sys.argv[1:]))
