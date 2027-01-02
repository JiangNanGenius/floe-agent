# SPDX-License-Identifier: MPL-2.0
"""Workbench overrides and process-local authentication. Called under Store.tx()."""

import json
import subprocess
import time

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


def credential(mode, cfg, key=""):
    # Secret Service attributes are public. Bind the opaque slot to this exact endpoint.
    slot = digest(encode([uid(cfg["keyring"]), cfg["provider"], cfg["baseUrl"]]))
    args = ["/usr/bin/secret-tool", mode]
    if mode == "store":
        args.append("--label=Floe Linux")
    try:
        result = subprocess.run(args + ["application", "floe-linux", "slot", slot],
                                input=key.encode(), stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=6, cwd="/")
        check(result.returncode == 0, "keyring")
        return result.stdout.decode().rstrip("\n")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        check(False, "keyring")


def selection_list(ids, key=""):
    check(type(ids) is list and len(ids) <= 2048)
    values = []
    for v in ids:
        if (isinstance(v, str) and v.strip() == v and v and len(v.encode()) <= 512
                and v.isprintable() and v not in values and not (key and key in v)):
            values.append(v)
    check(values and len(encode(values)) <= 262144)
    return values


def probe(engine, value, key, discover):
    import temporary_provider
    try:
        if discover:
            req = dict(provider=value["provider"], baseUrl=value["baseUrl"], key=key)
            reply = subprocess.run([engine, "--desktop-models"], input=encode(req), timeout=18,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd="/")
            check(reply.returncode == 0 and len(reply.stdout) <= 1048576)
            return dict(models=selection_list(json.loads(reply.stdout), key))
        until = time.monotonic() + 18
        def poll():
            check(time.monotonic() < until, "timeout")
        temporary_provider.stream(value, key, [dict(role="user", content="Reply OK.")],
                                  lambda part: None, engine=engine, poll=poll, verify=poll)
        return dict(connected=True)
    except Exception:
        check(False, "providerFailure")


class Session:
    def __init__(self, store, key=""):
        with store.tx() as db:
            cfg = current(db, False)
            self.initial = cfg["binding"]
            self.startup = key if cfg.get("baseUrl") and cfg.get("model") else ""
        self.revision = self.temporary = ""
        with store.tx() as db:
            local = current(db)
        if local.get("custom") and local.get("keyring"):
            try:
                saved = credential("lookup", local)
                if saved and saved.isascii() and saved.isprintable() and len(saved) <= 8192:
                    self.revision, self.temporary = local["revision"], saved
            except Exception:
                pass  # A locked keyring never downgrades to anonymous or the device key.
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
                    keyring=bool(cfg.get("keyring")),
                    selectedModels=cfg.get("selectedModels", [cfg["model"]] if cfg.get("model") else []),
                    reviewer=cfg.get("reviewer", ""),
                    thinking=cfg.get("thinking", False),
                    enabled=cfg["executor"],
                    temporary=bool(cfg.get("temporary")),
                    authenticated=bool(self.key(cfg)),
                    revision=revision,
                )
            check(req["revision"] == revision, "conflict")
            mode = req["mode"]
            value = dict(revision=uid())
            key = ""
            if mode in ("save", "discover", "probe"):
                check(engine.is_file(), "unavailable")
                value.update(validate(dict(req, model="discovery") if mode == "discover" else req))
                key = req.pop("key", "")
                if req.get("reuse") is True:
                    check(not key and cfg.get("custom") and self.key(cfg) and
                          all(cfg[k] == value[k] for k in ("baseUrl", "provider")), "conflict")
                    key = self.key(cfg)
                if key != "":
                    check(text(key, 8192).isascii() and key.isprintable() and key == key.strip())
                value["temporary"] = bool(key)
            else:
                check(mode == "reset" and cfg.get("custom"))
            if mode in ("save", "reset"):
                idle(db)
                if mode == "save":
                    ids = req.get("selectedModels", [value["model"]])
                    check(ids == selection_list(ids) and len(ids) <= 128 and value["model"] in ids)
                    reviewer = req.get("reviewer", "")
                    check((not reviewer or reviewer in ids) and type(reviewer) is str)
                    value.update(selectedModels=ids, reviewer=reviewer, thinking=req.get("thinking") is True)
                    if req.get("keyring") is True:
                        check(key, "keyring")
                        value["keyring"] = uid()
                        credential("store", value, key)
                db.execute("CREATE TABLE IF NOT EXISTS workbench_model(id INTEGER PRIMARY KEY,body BLOB)")
                db.execute("INSERT OR REPLACE INTO workbench_model VALUES(1,?)", (encode(value),))
                self.revision, self.temporary = value["revision"], key
        if mode in ("discover", "probe"):
            return probe(engine, value, key, mode == "discover")
        if cfg.get("keyring"):
            try:
                credential("clear", cfg)
            except Exception:
                return dict(saved=True, cleanupPending=True)
        return dict(saved=True)
