# SPDX-License-Identifier: MPL-2.0
"""Optional review on the configured provider. No tool permissions or approval receipts."""

import os
from pathlib import Path
import subprocess
import sys
import time

from files import parent
from store import encode


def opinion(engine, cfg, key, task, grant, name, args, poll):
    reviewer = cfg.get("reviewer")
    if (not reviewer or reviewer not in cfg.get("selectedModels", ()) or not task.get("workbench")
            or not task.get("localOnly") or task.get("peer") != "workbench"
            or any(k in task for k in ("webOrigin", "source", "sourcePlan", "goal", "goalLocal", "scheduledTurn"))
            or name not in ("files.create", "files.edit")):
        return None
    path = args["path"]
    with parent(grant, path):
        target = Path(grant["root"]) / path
        if target.is_symlink() or target.suffix.lower() not in (".md", ".txt", ".csv", ".rst"):
            return None
    req = dict(mode="automatic", provider=cfg["provider"], baseUrl=cfg["baseUrl"], model=reviewer,
               thinking=cfg.get("thinking", False), key=key, target=str(target),
               tool="workspace.createFile" if name == "files.create" else "workspace.writeFile",
               arguments=encode(args).decode(), instruction=task["prompt"])
    data = encode(req)
    if len(data) > 131072:
        return "ask"
    launch = [str(engine), "--approval"]
    if sys.platform == "linux":
        launch = [sys.executable, "-IB", str(Path(__file__).with_name("child.py")), str(os.getpid()), *launch]
    try:
        with subprocess.Popen(launch, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              env={"HOME": "/nonexistent", "LANG": "C.UTF-8", "PATH": "/usr/bin:/bin"},
                              cwd="/", start_new_session=True) as proc:
            try:
                deadline = time.monotonic() + (36 if req['thinking'] else 19)
                while time.monotonic() < deadline:
                    poll()
                    try:
                        result = proc.communicate(data, timeout=0.25)[0].strip()
                        if proc.returncode == 0 and result in (b"allow", b"deny", b"stopped"):
                            return result.decode()
                        break
                    except subprocess.TimeoutExpired:
                        data = None
            finally:
                if proc.poll() is None:
                    proc.kill()
    except OSError:
        pass
    return "ask"


def override(db, task, cfg, change=None):
    """Local thread choice, invalidated by changing the saved provider configuration."""
    from store import check
    thread = task.get("thread", task["id"])
    if change is not None:
        check(change["reviewer"] == "" or change["reviewer"] in cfg["selectedModels"])
        check(type(change["thinking"]) is bool and task["modelBinding"] == cfg["binding"])
        db.execute("CREATE TABLE IF NOT EXISTS desktop_review(thread TEXT PRIMARY KEY,grantID TEXT,"
                   "revision TEXT,reviewer TEXT,thinking INTEGER)")
        db.execute("INSERT OR REPLACE INTO desktop_review VALUES(?,?,?,?,?)",
                   (thread, task["grant"], cfg["revision"], change["reviewer"], change["thinking"]))
    if cfg.get("custom") and db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_review'").fetchone():
        row = db.execute("SELECT reviewer,thinking FROM desktop_review WHERE thread=? AND grantID=? AND revision=?",
                         (thread, task["grant"], cfg["revision"])).fetchone()
        if row:
            return dict(cfg, reviewer=row[0], thinking=bool(row[1]))
    return cfg
