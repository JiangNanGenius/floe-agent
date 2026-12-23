# SPDX-License-Identifier: MPL-2.0
"""Workbench overrides and process-local authentication. Called under Store.tx()."""

from urllib.parse import urlsplit

from store import Store, check, decode, digest, encode, https, text, uid


def selection(cfg):
    return dict(provider=cfg.get("provider", "chat"), baseUrl=cfg.get("baseUrl", ""), model=cfg.get("model", ""))


def endpoint(url):
    https(url, True)
    check(not any(c.isspace() or c in "\\?#" or not c.isprintable() for c in url))
    check(urlsplit(url).port != 0)
    return url


def validate(cfg):
    value = selection(cfg)
    check(value["provider"] in ("chat", "responses", "anthropic"))
    check(text(value["model"], 512).isprintable())
    endpoint(value["baseUrl"])
    return value


def idle(db):
    check(
        not db.execute(
            "SELECT 1 FROM tasks WHERE phase IN ('queued','running','waiting','cancelling') LIMIT 1"
        ).fetchone(),
        "busy",
    )


def configure(db, cfg):
    if selection(cfg) != selection(Store.config(db)):
        idle(db)
        # A -> B -> A must not resurrect the key supplied at service startup.
        cfg["modelGeneration"] = uid()


def current(db, local=True):
    cfg = Store.config(db)
    if local:
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='workbench_model'").fetchone():
            row = db.execute("SELECT body FROM workbench_model WHERE id=1").fetchone()
            if row:
                override = decode(row[0])
                cfg["revision"] = override["revision"]
                if "model" in override:
                    cfg.update(override, executor=True, custom=True)
    cfg["binding"] = digest(
        encode([selection(cfg), cfg.get("modelGeneration") if not cfg.get("custom") else "workbench"])
    )
    return cfg


def for_task(db, task):
    return current(db, task.get("workbench", False) or task.get("grantPeer") == "workbench")


def matches(cfg, task):
    # Older installations have no provenance. Never send legacy history after a switch.
    return (
        task.get("modelBinding") == cfg["binding"]
        if "modelBinding" in task
        else not cfg.get("revision") and not cfg.get("modelGeneration")
    )


def available(store, cfg):
    return not cfg.get("temporary") or bool(getattr(store, "models", None) and store.models.key(cfg))


class Session:
    def __init__(self, store, key=""):
        with store.tx() as db:
            cfg = current(db, False)
            self.initial = cfg["binding"]
            self.startup = key if cfg.get("baseUrl") and cfg.get("model") else ""
        self.revision = self.temporary = ""
        self.configured = bool(cfg.get("baseUrl") and cfg.get("model"))

    def key(self, cfg):
        if cfg.get("custom"):
            return self.temporary if self.revision == cfg["revision"] else ""
        if self.initial != cfg["binding"]:
            self.startup = ""
        return self.startup

    def request(self, store, req, engine):
        with store.tx() as db:
            cfg = current(db)
            revision = digest(encode([cfg["binding"], cfg.get("revision"), cfg["executor"]]))
            if req["mode"] == "read":
                return dict(
                    **selection(cfg),
                    custom=bool(cfg.get("custom")),
                    enabled=cfg["executor"],
                    temporary=bool(cfg.get("temporary")),
                    authenticated=bool(self.key(cfg)),
                    revision=revision,
                )
            check(req["revision"] == revision, "conflict")
            idle(db)
            value = dict(revision=uid())
            key = ""
            if req["mode"] == "save":
                check(engine.is_file(), "unavailable")
                value.update(validate(req))
                key = req.pop("key", "")
                if key != "":
                    check(text(key, 8192).isascii() and key.isprintable() and key == key.strip())
                value["temporary"] = bool(key)
            else:
                check(req["mode"] == "reset" and cfg.get("custom"))
            db.execute("CREATE TABLE IF NOT EXISTS workbench_model(id INTEGER PRIMARY KEY,body BLOB)")
            db.execute("INSERT OR REPLACE INTO workbench_model VALUES(1,?)", (encode(value),))
            # Discard rather than reuse a credential even if a disk failure aborts commit.
            self.revision, self.temporary = value["revision"], key
            return dict(saved=True)
