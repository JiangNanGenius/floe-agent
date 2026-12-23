# SPDX-License-Identifier: MPL-2.0
"""C1 follow-ups run in the owning resident service, never in an Agent or shell."""

import sqlite3
import time
from pathlib import Path

import quote
from store import Reject, check, decode, encode, text, uid

MUTATIONS = ("followStart", "followControl")
OPS = (*MUTATIONS, "followStatus")
DAY = 86400


def tables(db):
    db.execute(
        "CREATE TABLE IF NOT EXISTS follow_plans(peer TEXT,id TEXT,project TEXT,grantID TEXT,"
        "folder TEXT,kind TEXT,dev INTEGER,ino INTEGER,state TEXT,due INTEGER,seq INTEGER,body BLOB,seen BLOB,"
        "PRIMARY KEY(peer,id))"
    )
    db.execute("CREATE INDEX IF NOT EXISTS follow_due ON follow_plans(due)")
    # REPLACE does not reliably invoke a DELETE trigger. Fence both grant paths.
    db.execute(
        "CREATE TRIGGER IF NOT EXISTS follow_revoke AFTER DELETE ON grants BEGIN "
        "DELETE FROM follow_plans WHERE grantID=OLD.grantID; END"
    )
    db.execute(
        "CREATE TRIGGER IF NOT EXISTS follow_replace BEFORE INSERT ON grants BEGIN "
        "DELETE FROM follow_plans WHERE peer=NEW.peer AND project=NEW.project; END"
    )


def scope(db, grant, folder):
    check(grant["files"], "notShared")
    prefix = quote.scan_path(folder)
    root = Path(grant["root"])
    target = root / prefix
    for row in db.execute("SELECT root FROM grants WHERE project<>?", (grant["project"],)):
        other = Path(row[0])
        if root in other.parents:
            check(other != target and other not in target.parents, "notShared")
    try:
        return quote.identity(grant, folder)
    except OSError as exc:
        raise Reject("notShared") from exc


def get(db, peer, plan_id, grant=None):
    row = db.execute("SELECT * FROM follow_plans WHERE peer=? AND id=?", (peer, uid(plan_id))).fetchone()
    check(row and (not grant or row["grantID"] == grant), "notShared")
    return row


def update(db, row, plan, seen):
    changed = db.execute(
        "UPDATE follow_plans SET body=?,state=?,due=?,seen=?,seq=seq+1 WHERE peer=? AND id=? AND seq=?",
        (encode(plan), plan["state"], plan.get("nextAt"), seen, row["peer"], row["id"], row["seq"]),
    )
    check(changed.rowcount == 1, "conflict")


def control(db, row, action, revision):
    plan = decode(row["body"])
    check(type(revision) is int and revision == plan["revision"], "conflict")
    check(action in ("stop", "resume", "pause"))
    check(not plan.get("once") or action == "stop", "conflict")
    check(
        plan["state"] in {"pause": ("active",), "resume": ("paused",), "stop": ("active", "paused")}[action],
        "conflict",
    )
    plan["revision"] += 1
    plan["state"] = {"pause": "paused", "resume": "active", "stop": "stopped"}[action]
    if action == "resume":
        plan["nextAt"] = int(time.time())
    else:
        plan.pop("nextAt", None)
    update(db, row, plan, row["seen"])
    return plan


def handle(db, grant, req, fields, fingerprint):
    """Insert plan and receipt together. No filesystem or model side effect to replay."""
    tables(db)
    check(grant["files"], "notShared")
    peer, gid, project = grant["peer"], grant["grantID"], grant["project"]
    op = req["operation"]
    common = "version operation projectID grantID "
    if op == "followStatus":
        fields(req, common + "planID", "after")
        row = get(db, peer, req["planID"], gid)
        cursor = "a" + str(row["seq"])
        changed = "after" not in req or text(req["after"], 160) != cursor
        result = dict(nextCursor=cursor, changed=changed)
        if changed:
            result["plan"] = decode(row["body"])
        return result
    if op == "followStart":
        fields(req, common + "operationID folder kind", "once")
        check(req["kind"] in ("brief", "quote") and type(req.get("once", False)) is bool)
    else:
        fields(req, common + "operationID planID action revision")
    oid = uid(req["operationID"])
    original = db.execute("SELECT * FROM receipts WHERE peer=? AND id=?", (peer, oid)).fetchone()
    if original:
        check(original["grantID"] == gid, "notShared")
        check(original["hash"] == fingerprint, "conflict")
        return dict(receipt=decode(original["body"]))
    if op == "followStart":
        folder, kind = req["folder"], req["kind"]
        dev, ino = scope(db, grant, folder)
        active = db.execute(
            "SELECT grantID,folder,kind FROM follow_plans WHERE peer=? AND state!='stopped'", (peer,)
        ).fetchall()
        check(not any(tuple(r) == (gid, folder, kind) for r in active), "conflict")
        check(len(active) < 32, "busy")
        plan_id = oid
        plan = dict(
            planID=oid, folder=folder, kind=kind, state="active", revision=1, nextAt=int(time.time()), checks=[]
        )
        if req.get("once"):
            plan["once"] = True
        db.execute(
            "INSERT INTO follow_plans VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (
                peer,
                oid,
                project,
                gid,
                folder,
                kind,
                dev,
                ino,
                "active",
                plan["nextAt"],
                0,
                encode(plan),
                encode({}),
            ),
        )
    else:
        plan_id = uid(req["planID"])
        row = get(db, peer, plan_id, gid)
        control(db, row, req["action"], req["revision"])
    receipt = dict(operationID=oid, state="accepted", planID=plan_id)
    db.execute("INSERT INTO receipts VALUES(?,?,?,?,?)", (peer, oid, gid, fingerprint, encode(receipt)))
    return dict(receipt=receipt)


def run_due(store, stop, clock=time.time):
    now = int(clock())
    with store.tx() as db:
        if not store.config(db)["executor"]:
            return False
        row = db.execute("SELECT * FROM follow_plans WHERE due<=? ORDER BY due,rowid LIMIT 1", (now,)).fetchone()
        if not row:
            return False
        plan = decode(row["body"])

    def authorized(db):
        check(not stop.is_set(), "disconnected")
        current = db.execute(
            "SELECT 1 FROM follow_plans WHERE peer=? AND id=? AND grantID=? AND seq=?",
            (row["peer"], row["id"], row["grantID"], row["seq"]),
        ).fetchone()
        check(current, "conflict")
        grant = store.access(db, row["peer"], row["project"], row["grantID"])
        check(grant["files"], "notShared")
        return grant

    def checkpoint():
        with store.tx() as db:
            authorized(db)

    seen = row["seen"]
    binding = row["dev"], row["ino"]
    try:
        with store.tx() as db:
            grant = authorized(db)
            check(scope(db, grant, row["folder"]) == binding, "notShared")
        docs = quote.snapshot(grant, row["folder"], binding, checkpoint)
        prior = decode(seen)
        changed = {p: v for p, v in docs.items() if prior.get(p) != v[0]}
        report = dict(at=now, outcome="unchanged" if docs else "empty")
        if changed:
            report.update(outcome="draft", draft=quote.render(changed, row["kind"]))
        seen = encode({p: v[0] for p, v in docs.items()})
    except (OSError, ValueError, Reject):
        report = dict(at=now, outcome="failed")
    with store.tx() as db:
        fresh = db.execute(
            "SELECT seq FROM follow_plans WHERE peer=? AND id=?", (row["peer"], row["id"])
        ).fetchone()
        if not fresh or fresh[0] != row["seq"] or stop.is_set() or not store.config(db)["executor"]:
            return False
        try:
            grant = authorized(db)
            check(scope(db, grant, row["folder"]) == binding, "notShared")
        except Reject:
            report = dict(at=now, outcome="failed")
            seen = row["seen"]
        if plan.get("once"):
            plan["state"] = "stopped"
            plan.pop("nextAt", None)
        else:
            plan["nextAt"] = now + DAY
        plan["checks"] = sorted([*plan["checks"], report], key=lambda c: c["at"])[-7:]
        update(db, row, plan, seen)
    return True


def serve(store, stop):
    with store.tx() as db:
        tables(db)
    while not stop.is_set():
        try:
            if run_due(store, stop):
                continue
        except (sqlite3.Error, OSError, Reject):
            pass
        stop.wait(1)


def local(store, args):
    with store.tx() as db:
        tables(db)
        if args.action == "follow-list":
            plans = []
            for row in db.execute(
                "SELECT peer,project,grantID,body FROM follow_plans ORDER BY (state='stopped'),rowid DESC LIMIT 200"
            ):
                plan = decode(row["body"])
                checks = plan.pop("checks")
                plan.update(
                    peer=row["peer"],
                    projectID=row["project"],
                    grantID=row["grantID"],
                    last=checks[-1]["outcome"] if checks else None,
                )
                plans.append(plan)
            return dict(plans=plans)
        row = get(db, args.peer, args.plan)
        if args.action == "follow-stop":
            return control(db, row, "stop", args.revision)
        grant = store.access(db, args.peer, row["project"], row["grantID"])
        check(grant["files"], "notShared")
        return decode(row["body"])
