# SPDX-License-Identifier: MPL-2.0
"""Local composer preferences. The installed core owns protocol-specific support."""

import json
import subprocess
import tempfile
import threading

import models
from store import check, encode, uid

LEVELS = ("fast", "low", "medium", "high", "maximum")
DEFAULT = "automatic"


def identity(engine):
    try:
        s = engine.stat()
        return s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns
    except OSError:
        return None


def probe(engine, cfg):
    # No stdin start op, no credentials or inherited user environment. An old
    # core sees a malformed envelope followed by EOF and cannot start a run.
    data = encode(models.selection(cfg))
    if len(data) > 8192:
        return ()
    try:
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run(
                [str(engine), "--reasoning-options"], input=data + b"\n", cwd=temp,
                env={"PATH": "/usr/bin:/bin", "HOME": temp, "TMPDIR": temp, "LANG": "C.UTF-8"},
                timeout=2, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True,
            )
        if len(result.stdout) <= 256:
            values = json.loads(result.stdout)
            if type(values) is list and values == [v for v in LEVELS if v in values]:
                return tuple(values)
    except (ValueError, OSError, subprocess.SubprocessError):
        pass
    return ()


class Catalog:
    """At most one cached, model- and executable-specific, offline query."""

    def __init__(self, engine):
        self.engine = engine
        self.cache = (None, ())
        self.lock = threading.Lock()

    def key(self, cfg):
        stamp = identity(self.engine)
        return (stamp, cfg["binding"]) if stamp and cfg.get("model") and cfg.get("baseUrl") else None

    def refresh(self, cfg):
        # Called outside SQLite. Readers under a write lock never wait on a process.
        key = self.key(cfg)
        if key and self.cache[0] != key:
            with self.lock:
                if self.cache[0] != key:
                    self.cache = key, probe(self.engine, cfg)

    def options(self, cfg):
        key, values = self.cache
        return values if key and key == self.key(cfg) else ()


def available(store, cfg):
    catalog = getattr(store, "reasoning", None)
    return catalog.options(cfg) if catalog else ()


def local(t):
    return (t.get("workbench") is True and t.get("localOnly") is True
            and t.get("peer") == t.get("grantPeer") == "workbench"
            and not any(k in t for k in ("webOrigin", "goal", "goalLocal", "source", "sourcePlan")))


def preference(db, cfg):
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_effort'").fetchone():
        row = db.execute("SELECT level,revision FROM desktop_effort WHERE binding=?", (cfg["binding"],)).fetchone()
        if row:
            return row[0], row[1]
    return DEFAULT, ""


def describe(store, db, cfg):
    values = available(store, cfg)
    if values:
        saved, revision = preference(db, cfg)
        return dict(options=list(values), choice=saved if saved in values else DEFAULT, revision=revision)


def allowed(store, cfg, mode, level):
    values = available(store, cfg)
    check(values and (mode == "chat" or any(x != "fast" for x in values)), "unavailable")
    check(level == DEFAULT or level in values and (level != "fast" or mode == "chat"), "conflict")


def validate_draft(choice):
    check(type(choice) is dict and set(choice) == {"binding", "value"}
          and type(choice["binding"]) is str and len(choice["binding"]) == 64
          and all(c in "0123456789abcdef" for c in choice["binding"])
          and choice["value"] in (DEFAULT, *LEVELS))
    return choice


def set_model(store, db, cfg, req):
    level = req["reasoningEffort"]
    allowed(store, cfg, req["taskMode"], level)
    check(req["revision"] == preference(db, cfg)[1], "conflict")
    db.execute("CREATE TABLE IF NOT EXISTS desktop_effort(binding TEXT PRIMARY KEY,level TEXT,revision TEXT)")
    db.execute("INSERT OR REPLACE INTO desktop_effort VALUES(?,?,?)", (cfg["binding"], level, uid()))
    return describe(store, db, cfg)


def capture(store, db, req, mode, task=None):
    """Record the selected tier at admission, not when a queued message reaches the worker."""
    if "reasoningEffort" not in req:
        return {}
    check(req["mode"] in ("start", "follow", "enqueue"))
    cfg = models.current(db)
    check(cfg["binding"] == req.get("modelBinding"), "conflict")
    if task:
        check(local(task) and models.matches(cfg, task), "notShared")
    level = req["reasoningEffort"]
    allowed(store, cfg, mode, level)
    if mode != "chat":
        check(level == describe(store, db, cfg)["choice"], "conflict")
    return {"reasoningEffort": level} if level != DEFAULT else {}


def wire(store, cfg, t):
    if "reasoningEffort" not in t:
        return {}
    check(local(t) and models.matches(cfg, t), "notShared")
    store.reasoning.refresh(cfg)
    level = t["reasoningEffort"]
    allowed(store, cfg, t["taskMode"], level)
    return dict(reasoningEffort=level)
