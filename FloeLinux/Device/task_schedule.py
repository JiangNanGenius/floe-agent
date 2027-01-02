# SPDX-License-Identifier: MPL-2.0
"""One owner-confirmed schedule per native thread. Only the existing host polls it."""

import sqlite3
import time

import conversation_mode as modes
import desktop_ops
import library
import models
from continuation import replay, tables
from store import Reject, check, decode, digest, encode, text, uid
from tasks import ACTIVE, fields, save as save_task
from workbench import LOCAL, get_task

LIVE = ("active", "paused", "review")
ERRORS = (Reject, OSError, ValueError, KeyError, TypeError, OverflowError, RecursionError, sqlite3.Error)


def schema(db):
    db.execute(
        "CREATE TABLE IF NOT EXISTS task_schedules(thread TEXT PRIMARY KEY,grantID TEXT,state TEXT,due INTEGER,body BLOB)"
    )
    db.execute("CREATE INDEX IF NOT EXISTS schedules_due ON task_schedules(due) WHERE state='active'")


def record(raw):
    check(isinstance(raw, bytes))
    return decode(raw)


def read(db, thread):
    row = db.execute("SELECT body FROM task_schedules WHERE thread=?", (thread,)).fetchone()
    return record(row[0]) if row else None


def save(db, plan):
    plan["revision"] = uid()
    db.execute(
        "INSERT OR REPLACE INTO task_schedules VALUES(?,?,?,?,?)",
        (plan["thread"], plan["grant"], plan["state"], plan["due"], encode(plan)),
    )


def change_owner(db, thread, action):
    # Called within the same transaction as archive, delete or move.
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='task_schedules'").fetchone():
        return
    plan = read(db, thread)
    if not plan:
        return
    if action == "archive":
        if plan["state"] == "active":
            plan.update(state="paused", reason="archived")
            save(db, plan)
    else:
        check(action == "delete" or plan["state"] not in LIVE, "conflict")
        if action != "check":
            db.execute("DELETE FROM task_schedules WHERE thread=?", (thread,))


def owner(store, db, task, run, thread, grant):
    row = get_task(store, db, uid(task))
    check(
        row["id"] == task
        and row["run"] == uid(run)
        and row["grant"] == grant
        and row.get("thread", task) == uid(thread)
        and row["peer"] == row["grantPeer"] == LOCAL
        and row.get("localOnly") is True
        and row.get("workbench") is True
        and modes.mode(row) in ("agent", "chat")
        and not any(
            k in row for k in ("webOrigin", "goal", "goalLocal", "sourcePlan", "source", "executionTask")
        )
        and db.execute(
            "SELECT 1 FROM tasks WHERE id=? AND peer=? AND project=? AND grantID=? AND run=?",
            (task, LOCAL, row["project"], grant, run),
        ).fetchone(),
        "notShared",
    )
    check(not library.decorate(db, row, dict(thread=thread, title=""))["archived"], "notShared")
    return row


def binding(store, db, t):
    cfg = models.current(db)
    check(
        cfg.get("model")
        and cfg.get("baseUrl")
        and cfg["executor"]
        and models.available(store, cfg)
        and cfg["binding"] == t.get("modelBinding"),
        "model",
    )
    scope = None
    if not modes.is_ordinary(t):
        grant = store.access(db, LOCAL, t["project"], t["grant"], workbench=True)
        scope = [grant[k] for k in ("root", "dev", "ino", "files", "shell")]
    return digest(encode([t["project"], t["grant"], modes.mode(t), scope, cfg["binding"], cfg.get("revision")]))


def ready(t):
    return (
        t["phase"] == "completed"
        and library.removable(t)
        and not any(t.get(k) for k in ("nextTask", "stop", "inFlight", "pendingSteer"))
    )


def next_slot(due, hours, at):
    if due > at:
        return due
    if not hours:
        return None
    step = hours * 3600
    return due + ((at - due) // step + 1) * step


def view(store, db, t, plan, at):
    try:
        stamp = binding(store, db, t) if ready(t) else None
    except Reject:
        stamp = None
    result = dict(available=bool(stamp), binding=stamp, revision=plan["revision"] if plan else "", plan=None)
    if not plan:
        return result
    value = {k: plan.get(k) for k in ("state", "due", "hours", "text", "reason", "last", "skipped")}
    value["canResume"] = bool(
        plan["state"] == "paused"
        and plan["task"] == t["id"]
        and plan["run"] == t["run"]
        and stamp == plan["binding"]
        and next_slot(plan["due"], plan["hours"], at)
    )
    if plan.get("last"):
        last = owner(store, db, plan["task"], plan["run"], plan["thread"], plan["grant"])
        value["outcome"] = last["phase"]
    result["plan"] = value
    return result


def instruction(value):
    """Validate typed and received instructions under the same local rules."""
    prompt = text(value, 16384).strip()
    check(
        not desktop_ops._PRIVATE.search(prompt)
        and all(c.isprintable() or c in "\n\r\t" for c in prompt)
    )
    return prompt


def request(store, req, clock=time.time):
    mode = req["mode"]
    base = "action mode projectID thread task run"
    check(req["action"] == "task-schedule" and mode in ("list", "create", "pause", "resume", "cancel"))
    fields(
        req,
        base
        + ("" if mode == "list" else " revision operationID confirmed")
        + (" binding due hours text" if mode == "create" else ""),
    )
    thread = uid(req["thread"])
    grant = modes.ORDINARY if req["projectID"] is None else uid(req["projectID"])
    with store.tx() as db:
        t = owner(store, db, req["task"], req["run"], thread, grant)
        modes.require_project(t, req["projectID"])
        schema(db)
        plan = read(db, thread)
        check(not plan or (plan["grant"] == grant and plan["thread"] == thread), "notShared")
        now = int(clock())
        if mode == "list":
            return view(store, db, t, plan, now)
        check(req["confirmed"] is True)
        op = uid(req["operationID"])
        stamp = digest(encode(["schedule", req]))
        tables(db)
        if replay(db, op, stamp):
            return view(store, db, t, plan, now)
        check((plan["revision"] if plan else "") == req["revision"], "conflict")
        if mode == "create":
            check(not plan or plan["state"] not in LIVE, "conflict")
            check(ready(t) and req["binding"] == binding(store, db, t), "conflict")
            due, hours = req["due"], req["hours"]
            check(
                type(due) is int and now < due <= now + 366 * 86400 and type(hours) is int and 0 <= hours <= 168
            )
            prompt = instruction(req["text"])
            plan = dict(
                id=op,
                thread=thread,
                grant=grant,
                task=t["id"],
                run=t["run"],
                binding=req["binding"],
                state="active",
                due=due,
                hours=hours,
                text=prompt,
            )
        elif mode == "pause":
            check(plan and plan["state"] == "active", "conflict")
            plan.update(state="paused", reason=None)
        elif mode == "resume":
            check(
                plan and plan["state"] == "paused" and view(store, db, t, plan, now)["plan"]["canResume"],
                "conflict",
            )
            if plan["due"] <= now:
                plan["skipped"] = plan["due"]
            plan.update(state="active", reason=None, due=next_slot(plan["due"], plan["hours"], now))
        else:
            check(plan and plan["state"] in LIVE, "conflict")
            plan.update(state="cancelled", due=None, text="", reason=None)
        save(db, plan)
        db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, stamp, encode(dict(schedule=plan["id"]))))
        return view(store, db, t, plan, now)


def dispatch(store, db, p, at, cutoff):
    due = p["due"]
    next_due = next_slot(due, p["hours"], at)
    if due <= cutoff:
        p.update(skipped=due, due=next_due, state="active" if next_due else "missed")
        return
    t = owner(store, db, p["task"], p["run"], p["thread"], p["grant"])
    check(p["binding"] == binding(store, db, t), "model")
    if t["phase"] in ACTIVE and next_due:
        p.update(skipped=due, due=next_due)
        return
    check(ready(t), "review")
    # A fresh operation is independent of every draft. Follow inherits mode,
    # workspace and normal approvals. The receipt and next slot commit together.
    op = uid()
    child = desktop_ops.follow(
        store,
        db,
        t,
        dict(
            action="compose",
            mode="follow",
            task=t["id"],
            run=t["run"],
            projectID=modes.project_id(t),
            operationID=op,
            text=p["text"],
        ),
    )
    child["scheduledTurn"] = True
    save_task(db, child)
    db.execute("UPDATE local_ops SET origin=? WHERE id=?", ("schedule:" + p["id"] + ":" + str(due), op))
    p.update(
        last=due,
        task=child["id"],
        run=child["run"],
        state="active" if next_due else "sent",
        due=next_due,
        reason=None,
    )


class Clock:
    """Skip slots elapsed without a running host rather than catching up on restart."""

    def __init__(self, clock=time.time):
        self.clock = clock
        self.cutoff = self.last = int(clock())

    def tick(self, store, db):
        at = int(self.clock())
        if at == self.last:
            return
        if at < self.last or at - self.last > 15:
            self.cutoff = max(self.cutoff, at, self.last)
        self.last = at
        if not db.execute("SELECT 1 FROM sqlite_master WHERE name='task_schedules'").fetchone():
            return
        rows = db.execute(
            "SELECT * FROM task_schedules WHERE state='active' AND due<=? ORDER BY due LIMIT 8", (at,)
        ).fetchall()
        for row in rows:
            db.execute("SAVEPOINT schedule_slot")
            try:
                p = record(row["body"])
                check(
                    p["state"] == row["state"]
                    and type(p["due"]) is int
                    and p["due"] == row["due"]
                    and not desktop_ops._PRIVATE.search(text(p["text"], 16384))
                    and p["thread"] == row["thread"]
                    and p["grant"] == row["grantID"]
                    and type(p["hours"]) is int
                    and 0 <= p["hours"] <= 168
                )
                dispatch(store, db, p, at, self.cutoff)
                save(db, p)
            except ERRORS as exc:
                db.execute("ROLLBACK TO schedule_slot")
                try:
                    p = record(row["body"])
                    p.update(
                        state="review", reason="model" if str(exc) == "model" else "review", revision=uid()
                    )
                    db.execute(
                        "UPDATE task_schedules SET state='review',body=? WHERE thread=?",
                        (encode(p), row["thread"]),
                    )
                except ERRORS:
                    db.execute("UPDATE task_schedules SET state='review' WHERE thread=?", (row["thread"],))
            finally:
                db.execute("RELEASE schedule_slot")
