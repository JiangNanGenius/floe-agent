#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run against either assembled CLI. All mutations use disposable copies only."""

from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile

exe = Path(sys.argv[1]).resolve()
index = exe.parent / "cli-providers.json"
data = json.loads(index.read_bytes())
assert data["version"] == 1
rows = data["providers"]
public = [{k: v for k, v in row.items() if k != "aliases"} for row in rows]
assert rows and all(row["api"] in ("openai", "anthropic") for row in rows)
assert all(row["endpoint"].endswith("/chat/completions" if row["api"] == "openai" else "/v1/messages") for row in rows)

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    home = root / "no-state"
    sentinel = "DO-NOT-REFLECT-SYNTHETIC-VALUE"

    def run(*args, zh=False, code=0, binary=exe):
        env = dict(HOME=str(home), PATH="/usr/bin:/bin", COLUMNS="40",
                   LANG="zh_CN.UTF-8" if zh else "C", FLOE_ENDPOINT=sentinel,
                   FLOE_MODEL=sentinel, FLOE_API_KEY=sentinel)
        p = subprocess.run([str(binary), *args], env=env, cwd=root, timeout=8, capture_output=True,
                           text=True, stdin=subprocess.DEVNULL)
        assert sentinel not in p.stdout + p.stderr and "\x1b" not in p.stdout + p.stderr
        assert p.returncode == code, (p.returncode, code)
        assert not home.exists()
        if code:
            assert not p.stdout and p.stderr
        return p.stdout

    assert "help providers" in run("--help")
    assert run("providers", "--help") == run("help", "providers")
    assert "离线" in run("help", "providers", zh=True)
    assert json.loads(run("providers")) == public
    assert run("providers", "--compact").count("\n") == 1
    assert json.loads(run("providers", "--compact", zh=True)) == public
    for api in ("openai", "anthropic"):
        subset = [p for p in public if p["api"] == api]
        assert subset and json.loads(run("providers", "--api", api)) == subset
    row = rows[0]
    assert json.loads(run("providers", "--provider", row["id"].upper())) == [public[0]]
    for term in (row["name"], row["aliases"][0], row["endpoint"].split("/")[2], row["models"][0]):
        hits = json.loads(run("providers", "--search", term))
        assert any(h["id"] == row["id"] and row["models"][0] in h["models"] for h in hits)
    for item in rows:
        if item["id"] == "together" and item["endpoint"].startswith("https://api.together.ai/"):
            result = json.loads(run("providers", "--search", "api.together.xyz"))
            assert result == [p for p in public if p["id"] == "together"]
    detail = run("providers", "--provider", row["id"], "--human")
    assert row["endpoint"] in detail and "--model " + row["models"][0] in detail
    assert "未核验" in run("providers", "--human", zh=True)
    assert json.loads(run("providers", "--search", sentinel)) == []
    assert "没有匹配" in run("providers", "--search", sentinel, "--human", zh=True)
    for invalid in (["--api", "responses"], ["--search"], ["--provider", " "],
                    ["--compact", "--human"], ["--human", "--human"], ["--key=" + sentinel],
                    ["--state-root", str(home)], ["--search", "bad\nquery"]):
        run("providers", *invalid, code=2)

    sample = root / "floe-linux"
    shutil.copy2(exe.parent / "floe-linux-core" if (exe.parent / "floe-linux-core").exists() else exe, sample)
    for lib in exe.parent.glob("*.so*"):
        (root / lib.name).symlink_to(lib)
    assert "help providers" not in run("--help", binary=sample)
    run("providers", code=2, binary=sample)
    target = root / index.name
    for invalid in (b"{", b"x" * 1048577, json.dumps({**data, "version": 2}).encode(),
                    json.dumps({"version": 1, "providers": [{**row, "name": "\x1b" + sentinel}]}).encode(),
                    json.dumps({"version": 1, "providers": [{**row, "endpoint": "https://a:b@example.org/"}]}).encode()):
        target.write_bytes(invalid)
        run("providers", code=2, binary=sample)
    assert run("--version", binary=sample) == run("--version")
    print("PASS local index, filters, locale, compact JSON, no state, invalid or missing catalog, old version command")
