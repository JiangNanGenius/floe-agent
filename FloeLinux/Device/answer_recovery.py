# SPDX-License-Identifier: MPL-2.0
"""One explicitly requested, tool-free generation on a verified local turn."""

import conversation_mode as modes
import library
import models
from continuation import access_task, replay, tables
from store import Reject, check, digest, encode, now, uid
from tasks import ACTIVE, fields, save
from workbench import LOCAL, input_stamp

LIMIT = 512 * 1024


def eligible(t):
    return (
        t.get("localOnly") is True
        and t.get("workbench") is True
        and t["peer"] == t["grantPeer"] == LOCAL
        and t.get("taskMode") in ("chat", "agent")
        and not any(
            k in t
            for k in ("webOrigin", "goal", "goalLocal", "plan", "sourcePlan", "source", "executionTask")
        )
        and not any(
            t.get(k)
            for k in (
                "attachments",
                "activities",
                "inFlight",
                "created",
                "edits",
                "uncertain",
                "queue",
                "backlog",
                "order",
                "nextTask",
                "card",
                "pendingSteer",
            )
        )
    )


def boundary(store, db, t):
    from desktop_ops import _PRIVATE, messages

    cfg = models.current(db)
    check(
        eligible(t) and models.matches(cfg, t) and cfg["executor"] and models.available(store, cfg),
        "conflict",
    )
    grant = access_task(store, db, t)
    scope = None if modes.is_ordinary(t) else [grant[k] for k in ("root", "dev", "ino", "files", "shell")]
    check(t["prompt"].strip() and not _PRIVATE.search(t["prompt"]), "conflict")
    return digest(encode([input_stamp(t), scope, cfg.get("revision"), messages(db, t)]))


def token(store, db, t, action):
    return digest(
        encode([action, boundary(store, db, t), t["output"], t.get("answerOffset", 0), t.get("stop")])
    )


def mark(store, db, t, dispatched, outcome):
    """Only an observed engine terminal or an acknowledged local stop earns an offer."""
    t.pop("answerJob", None)
    t.pop("answerOffer", None)
    t.pop("answerManual", None)
    if (
        t.get("workbench")
        and t.get("localOnly")
        and t.get("nativeInput")
        and "webOrigin" not in t
        and not t.get("goalLocal")
        and (dispatched.get("_limited") or (outcome == "cancelled" and t.get("stop")))
    ):
        t["answerManual"] = True
    proof = dispatched.get("_plain")
    if not proof or not eligible(t):
        return
    try:
        if proof != boundary(store, db, t):
            return
        if outcome == "completed" and dispatched.get("_limited"):
            from desktop_ops import _PRIVATE

            part = t["output"][t.get("answerOffset", 0) :]
            if not part.strip() or len(part.encode()) > LIMIT or _PRIVATE.search(part):
                return
            action = "resume"
        elif outcome == "cancelled" and t.get("stop") and t.get("reason") == "stopRequested":
            if not db.execute("SELECT 1 FROM local_ops WHERE id=?", (t["stop"],)).fetchone():
                return
            action = "retry"
        else:
            return
        t["answerOffer"] = dict(action=action, stamp=token(store, db, t, action))
    except (Reject, ValueError, KeyError, OSError, TypeError):
        return


def offer(store, db, t, info):
    value = t.get("answerOffer")
    if not value or info.get("archived") or not eligible(t):
        return None
    try:
        action = {"completed": "resume", "cancelled": "retry"}[t["phase"]]
        if value != dict(action=action, stamp=token(store, db, t, action)):
            return None
        # A schedule pins its last dispatched run. Never replace it implicitly.
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='task_schedules'").fetchone():
            import task_schedule

            plan = task_schedule.read(db, t.get("thread", t["id"]))
            if plan and plan["task"] == t["id"]:
                return None
        return dict(action=action, revision=digest(encode([value, info["metadata"], t["version"]])))
    except (Reject, ValueError, KeyError, OSError, TypeError):
        return None


def request(store, db, t, req):
    fields(req, "mode task projectID run operationID change revision confirmed", "action")
    check(req["confirmed"] is True)
    modes.require_project(t, req["projectID"])
    op = uid(req["operationID"])
    tables(db)
    fingerprint = digest(encode(["answer", req]))
    previous = replay(db, op, fingerprint)
    if previous:
        check(previous["receipt"] == dict(task=t["id"], run=t["run"]), "conflict")
        return
    check(t["run"] == uid(req["run"]) and t["id"] == req["task"], "conflict")
    info = library.decorate(db, t, dict(thread=t.get("thread", t["id"]), title=""))
    check(offer(store, db, t, info) == dict(action=req["change"], revision=req["revision"]), "conflict")
    check(db.execute("SELECT count(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32, "busy")
    # A new run fences old controls. Preserve the message, visible answer and all draft rows.
    for key in ("answerOffer", "answerManual", "reason", "stop"):
        t.pop(key, None)
    t.update(run=uid(), phase="queued", started=now())
    if req["change"] == "retry":
        t["answerOffset"] = len(t["output"])
    t["nativeInput"] = input_stamp(t)
    t["answerJob"] = dict(action=req["change"], stamp=token(store, db, t, req["change"]))
    save(db, t)
    db.execute(
        "INSERT INTO local_ops VALUES(?,NULL,?,?)",
        (op, fingerprint, encode(dict(task=t["id"], run=t["run"]))),
    )


def prepare(store, db, t, current):
    """Reverify on actual dispatch. No tool or hidden attachment content in this request."""
    job = t.get("answerJob")
    action = job["action"] if job else None
    if job:
        check(
            action in ("resume", "retry")
            and current["answerJob"] == job
            and job["stamp"] == token(store, db, current, action),
            "conflict",
        )
    if eligible(current) and current.get("nativeInput") == input_stamp(current):
        try:
            t["_plain"] = boundary(store, db, current)
        except (Reject, ValueError, KeyError, OSError, TypeError):
            if job:
                raise
    if job:
        check(t.get("_plain"), "conflict")
    return action


def active(t):
    return bool(t.get("answerJob") and t["phase"] in ACTIVE)
