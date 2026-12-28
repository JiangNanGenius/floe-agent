#!/usr/bin/env python3
"""Verify the OTA Debug bundle with isolated local synthetic projects and no user account."""
import json
import mmap
import os
from pathlib import Path
import subprocess
import sys


def main():
    if len(sys.argv) != 3:
        raise SystemExit("verify_web_ui.py <Debug Floe Agent.app> <new evidence directory>")
    app, out = (Path(arg).resolve() for arg in sys.argv[1:])
    os.umask(0o077)
    src = Path(__file__).resolve().parents[2] / "FloeWebUI" / "public"
    binary = app / "Contents/MacOS/Floe Agent"
    # A release binary ignores the isolated smoke flags. Never start one here.
    debug = binary.with_name("Floe Agent.debug.dylib")
    with debug.open("rb") as handle, mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as image:
        if image.find(b"--web-ui-settings-only") < 0:
            raise SystemExit("Expected a WebUI-enabled Debug smoke app")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    for name in ("index.html", "app.css", "app.js", "brand.png"):
        if (src / name).read_bytes() != (app / "Contents/Resources" / name).read_bytes():
            raise SystemExit("Bundle mismatch for " + name)
    out.mkdir(mode=0o700)
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": os.environ["HOME"], "LANG": "zh_CN.UTF-8"}
    failed = []
    for mode, flag, required in [
        ("tasks", "--web-ui-only", {"pair", "defaultOff", "scope", "assets", "task", "desktopApproval",
                                    "revoke", "shutdown", "restart", "disabled", "restartReplay", "secondCreate",
                                    "stopRequest", "stop", "stopReplay"}),
        ("settings", "--web-ui-settings-only", {"defaultOff", "collapsedThenReopened", "openBrowser", "browserPaired"} |
         {size + test for size in ("wide", "narrow") for test in ("General", "Enabled", "Disabled", "NoOpen")}),
    ]:
        folder = out / mode
        folder.mkdir(mode=0o700)
        report = folder / "report.json"
        process = subprocess.run([binary, "--unified-smoke-report", report, flag, "-AppleLanguages", "(zh-Hans)",
                                  "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"],
                                 cwd=folder, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, timeout=70)
        results = json.loads(report.read_text()) if report.exists() else {}
        missing = required - results.keys()
        bad = [k for k, passed in results.items() if passed is not True]
        print(mode, "exit", process.returncode, "checks", len(results), "missing", sorted(missing), "failed", bad)
        if process.returncode or missing or bad:
            failed.append(mode)
    if failed:
        raise SystemExit("Check " + ", ".join(failed))


if __name__ == "__main__":
    main()
