#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the real CLI with temporary package layouts and synthetic state, without a model."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import uuid


def check(root, target):
    source = target.resolve()
    wrapper = Path(__file__).resolve().with_name("floe-linux")
    if (source.parent / "floe-linux-core").is_file():
        source = source.parent / "floe-linux-core"
    bindir = root / "bin"
    bindir.mkdir()
    cli = bindir / "floe-linux"
    shutil.copy2(source, cli)
    for lib in source.parent.glob("*.so*"):
        if lib.is_file():
            (bindir / lib.name).symlink_to(lib.resolve())
    state = root / ".floe-state"
    work = root / "floe-work"
    count = 0

    def call(*args, zh=False, stdin=b"", code=0):
        nonlocal count
        env = {"HOME": str(root), "TMPDIR": str(root), "PATH": "/usr/bin:/bin",
               "LC_ALL": "zh_CN.UTF-8" if zh else "C", "TERM": "dumb", "COLUMNS": "40",
               "FLOE_MODEL": "NEVER_PRINT_THIS_MODEL_NAME"}
        r = subprocess.run([str(cli), *args], cwd=root, env=env, input=stdin, capture_output=True, timeout=12)
        assert r.returncode == code, (args[:2], r.returncode, code)
        # A failed run still returns a structured receipt on stdout.
        usage_error = code in (2,3)
        assert not (r.stdout if usage_error else r.stderr), args[:2]
        output = (r.stderr if usage_error else r.stdout).decode()
        assert "NEVER_PRINT_THIS_MODEL_NAME" not in output and "\x1b" not in output
        count += 1
        return output

    home = call()
    assert "help chat" in home and "help task" in home
    assert not any("help "+x in home for x in ("device", "desktop", "tools"))
    assert home == call("--help") == call("-h") == call("help")
    assert "对话" in call(zh=True)
    assert "task schedule" in call("help", "all")
    assert "floe-linux bridge digest" in call("help", "bridge", "digest")
    assert "--mode execution" in call("probe", "-h")
    for topic in ("chat", "task", "bridge", "probe"):
        assert call(topic, "--help") == call("help", topic)
    for action in ("init", "run", "list", "status", "wait", "events", "logs", "results", "schedule", "cancel", "recover"):
        text = call("help", "task", action)
        assert text == call("task", action, "--help")
        assert "floe-linux task "+action in text and "--state-root" in text
        assert text != call("task", action, "-h", zh=True)
    for action in ("device", "tools", "desktop", "unknown"):
        call("help", action, code=2)
    assert not state.exists() and not work.exists()
    print("PASS minimal layout, topic aliases, languages, no state on help")

    # Sentinels are never to be run. They model presence only, not actual tool or GUI support.
    for name in ("Tools/floe_tools.py", "Device/device.py", "Desktop/desktop.py"):
        path = bindir / name
        path.parent.mkdir()
        path.write_text("raise SystemExit(91)\n")
        path.chmod(0o755)
    (bindir / "floe-tools").symlink_to("Tools/floe_tools.py")
    assert "help tools" in call() and "help device" not in call()
    assert "floe-tools calc" in call("help", "tools")
    assert "floe-linux tools --help" not in call("help", "tools")
    cli.rename(bindir / "floe-linux-core")
    shutil.copy2(wrapper, cli)
    assert "help device" in call() and "help desktop" in call()
    assert call() == call("-h") == call("--help")
    assert "floe-linux tools --help" in call("help", "tools")
    assert "device --state-root" in call("help", "device")
    assert "floe-linux desktop" in call("help", "desktop")
    assert not state.exists() and not work.exists()
    print("PASS standalone + tools and wrapped device layout, no optional launch")

    flags = ["--mode", "execution", "--state-root", str(state)]
    scope = [*flags, "--workspace", str(work), "--owner", "qa"]
    work.mkdir()
    (work/"sample.txt").write_text("abc")
    call("task", "init", *flags)
    assert "Idle" in call("task", "status", *flags, "--human")
    assert "空闲" in call("task", "status", *flags, "--human", zh=True)
    assert "没有匹配" in call("task", "list", *flags, "--human", zh=True)
    call("task", "list", *flags, "--human", "--compact", code=2)
    call("task", "list", *flags, "--human", "--human", code=2)
    call("task", "run", *scope, "--summary", "--human", code=2)
    call("task", "status", "--mode", "bridge", "--state-root", str(state), "--human", code=3)
    call("task", "events", *flags, "--human", code=2)
    call("chat", *scope, "--interactive", "--human", code=2)
    message = call("probe", "--mode", "x\x1b[2J\r\ny\u202e", code=2)
    assert len(message.splitlines()) == 1 and "\u202e" not in message
    repl = call("chat", *scope, "--interactive", stdin=b"/help\n/new\n/history\n/quit\n", zh=True)
    assert "新对话" in repl and "/resume UUID" in repl
    assert json.loads(call("task", "list", *flags)) == []
    print("PASS idle, empty, invalid combinations, mode boundary, escaped diagnostic and /help")

    run = json.loads(call("task", "run", *scope, "--summary", "--name", "DO_NOT_RENDER_NOTE"))
    rid = run["run"]["runID"]
    assert str(uuid.UUID(rid)).upper() == rid
    for action in ("list", "status"):
        plain = call("task", action, *flags)
        compact = call("task", action, *flags, "--compact")
        assert json.loads(plain) == json.loads(compact) and len(compact.splitlines()) == 1
        assert len(plain.splitlines()) > 1
        for zh in (False,True):
            text = call("task", action, *flags, "--human", zh=zh)
            assert rid in text and ("已完成" if zh else "Completed") in text
            assert str(root) not in text and "DO_NOT_RENDER_NOTE" not in text
            assert all(len(line) <= 40 for line in text.splitlines())
    assert "No matching" in call("task", "list", *flags, "--owner", "other", "--human")
    assert rid in call("task", "list", *flags, "--task", run["run"]["taskID"], "--human")
    failed = json.loads(call("task", "run", *scope, "--command", "exit 7", code=8))
    last = call("task", "list", *flags, "--limit", "1", "--human")
    assert "Failed" in last and failed["run"]["runID"] in last and rid not in last
    assert "失败" in call("task", "status", *flags, "--human", zh=True)
    print("PASS JSON equality, filters, IDs, narrow text, privacy, completed and failed")
    print("PASS", count, "CLI invocations")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check(Path(folder).resolve(), Path(sys.argv[1]))
