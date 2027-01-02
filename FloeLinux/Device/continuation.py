# SPDX-License-Identifier: MPL-2.0
"""Host-only recovery. No Device Link verbs or remote continuation receipts."""

import os

import conversation_mode as modes
import models
from files import Revision, parent, read_revision
from store import Reject, check, decode, digest, encode, now, text, uid
from tasks import ACTIVE, control, detail, load, save


def owner(t):
    # "local" cannot be an authenticated endpoint ID, including on older hosts.
    return t["grantPeer"] if t.get("localOnly") else t["peer"]


def access_task(store, db, t):
    if modes.is_ordinary(t):
        check(models.current(db)["executor"], "notShared")
        if t.get("privateFiles"):
            import native_workspace
            return native_workspace.private(store, t)
        return dict(files=False, shell=False)
    return store.access(
        db, owner(t), t["project"], t["grant"], workbench=t.get("localOnly") and owner(t) == "workbench"
    )


def file_stamp(grant, path):
    with parent(grant, path) as (folder, name):
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
        try:
            v = Revision.read(grant, fd)
            return dict(
                device=v.device,
                inode=v.inode,
                modified=v.modified,
                changed=v.changed,
                mode=v.mode,
                digest=digest(v.original),
            )
        finally:
            os.close(fd)


def record_stamp(grant, path, expected, identity):
    try:
        stamp = file_stamp(grant, path)
        if stamp["digest"] == expected and (stamp["device"], stamp["inode"], stamp["modified"]) == (
            identity.st_dev,
            identity.st_ino,
            identity.st_mtime_ns,
        ):
            return stamp
    except (OSError, Reject, ValueError):
        pass
    return None


def check_change(store, grant, t, entry):
    result = {k: entry[k] for k in ("path", "before", "after", "approval") if k in entry}
    result.update(version="unverified", backup="none", matches=False)
    path = entry["path"]
    try:
        current = file_stamp(grant, path)
        result["current"] = current
        if current["digest"] != entry["after"]:
            result["version"] = "modified"
        elif not entry.get("stamp"):
            result["version"] = "noRecordedIdentity"
        elif current != entry["stamp"]:
            result["version"] = "replaced"
        else:
            result["version"] = "matches"
    except FileNotFoundError:
        result["version"] = "missing"
    except (OSError, Reject, ValueError):
        result["version"] = "unsafe"
    if "before" in entry:
        try:
            root = os.open(store.root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                info, _ = read_revision(root, uid(entry["approval"]))
            finally:
                os.close(root)
            check(info["path"] == path and info["projectID"] == t["project"] and info["runID"] == t["run"])
            check(info["before"] == entry["before"] and info["after"] == entry["after"])
            result["backup"] = "verified"
        except (OSError, Reject, ValueError, KeyError, TypeError, AttributeError):
            result["backup"] = "unverified"
    result["matches"] = result["version"] == "matches" and result["backup"] == "verified"
    return result


def inventory(store, grant, t):
    changes = [check_change(store, grant, t, e) for e in t.get("edits", []) + t.get("created", [])]
    uncertain = list(t.get("uncertain", []))
    if t.get("inFlight"):
        uncertain.append(t["inFlight"])
    if not t.get("effectLog"):
        uncertain.append(dict(reason="legacyIncompleteHistory"))
    return dict(task=t["id"], run=t["run"], phase=t["phase"], changes=changes, unknownEffects=uncertain)


def project_changes(store, db, args):
    grant = store.access(db, args.peer, args.project, args.grant)
    check(grant["files"], "notShared")
    check(0 <= args.offset <= 100000)
    rows = db.execute(
        "SELECT body FROM tasks WHERE peer=? AND project=? AND grantID=? ORDER BY updated DESC,id LIMIT 11 OFFSET ?",
        (args.peer, args.project, args.grant, args.offset),
    ).fetchall()
    return dict(
        readOnly=True, entries=[inventory(store, grant, decode(r[0])) for r in rows[:10]], hasMore=len(rows) > 10
    )


def snapshot(store, db, grant, t):
    cfg = models.for_task(db, t)
    check(models.matches(cfg, t), "conflict")
    model = {k: cfg.get(k) for k in ("baseUrl", "provider", "model")}
    check(model["model"] and model["baseUrl"], "unavailable")
    return dict(
        **inventory(store, grant, t),
        **({"taskMode": modes.mode(t), "plan": t.get("plan", "")} if modes.mode(t) != "agent" else {}),
        project=t["project"],
        grant=t["grant"],
        name=grant["name"],
        source=t.get("source"),
        grantPeer=owner(t),
        files=bool(grant["files"]),
        model=model,
        version=t["version"],
        reason=t.get("reason"),
        prompt=t["prompt"],
        partialOutput=t["output"],
        activities=t["activities"],
        pendingInputs=len(t.get("queue", [])),
        readOnly=True,
        localOnly=True,
    )


def check_dispatch(store, db, grant, t):
    if not t.get("localOnly") or t.get("workbench"):
        return
    src = t["source"]
    original = load(db, src["task"], src["peer"], t["grant"], local=True)
    check(original["run"] == src["run"] and original["phase"] == "interrupted", "conflict")
    check(modes.mode(original) == modes.mode(t), "conflict")
    check(digest(encode(snapshot(store, db, grant, original))) == t["reviewDigest"], "conflict")


def tables(db):
    db.execute("CREATE TABLE IF NOT EXISTS local_reviews(run TEXT PRIMARY KEY,hash TEXT,expires REAL)")
    db.execute(
        "CREATE TABLE IF NOT EXISTS local_ops(id TEXT PRIMARY KEY,origin TEXT UNIQUE,hash TEXT,receipt BLOB)"
    )


def replay(db, operation, fingerprint):
    row = db.execute("SELECT hash,receipt FROM local_ops WHERE id=?", (operation,)).fetchone()
    if row:
        check(row["hash"] == fingerprint, "conflict")
        return dict(receipt=decode(row["receipt"]))


def cancel_private(db, t, operation):
    tables(db)
    fingerprint = modes.fingerprint(["stop", t["id"], t["run"]], modes.mode(t))
    result = replay(db, operation, fingerprint)
    if result:
        return result
    response = control(
        db,
        t,
        dict(version=1, operation="stop", operationID=operation, conversationID=t["id"], runID=t["run"]),
        operation,
    )
    receipt = dict(
        operationID=operation,
        state="pending" if t.get("stop") == operation else "accepted",
        conversationID=t["id"],
        runID=t["run"],
        response=response,
    )
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (operation, fingerprint, encode(receipt)))
    return dict(receipt=receipt)


def resume(store, db, t, grant, args, instruction):
    # A project-free thread cannot become a project-scoped CLI continuation.
    check(not modes.is_ordinary(t) and not t.get("goalLocal"), "notShared")
    if t["phase"] in ACTIVE:
        return dict(viewOnly=True, phase=t["phase"], detail=detail(t), nextCursor="c" + str(t["version"]))
    check(t["phase"] == "interrupted" and not t.get("stop"), "conflict")
    tables(db)
    source = dict(task=t["id"], run=t["run"], peer=t["peer"])
    task_mode = modes.mode(t)
    if args.confirm:
        check(args.id and instruction)
        fingerprint = modes.fingerprint(["continue", source, args.confirm, instruction], task_mode)
        result = replay(db, args.id, fingerprint)
        if result:
            return result
        check(
            not db.execute("SELECT 1 FROM receipts WHERE peer=? AND id=?", (owner(t), args.id)).fetchone(),
            "conflict",
        )
    prior = db.execute("SELECT receipt FROM local_ops WHERE origin=?", (t["run"],)).fetchone()
    if prior:
        check(not args.confirm, "conflict")
        return dict(viewOnly=True, receipt=decode(prior[0]))
    report = snapshot(store, db, grant, t)
    fingerprint_review = digest(encode(report))
    if not args.confirm:
        check(not args.id)
        expiry = now() + 240
        db.execute("INSERT OR REPLACE INTO local_reviews VALUES(?,?,?)", (t["run"], fingerprint_review, expiry))
        return dict(review=report, reviewDigest=digest(encode([fingerprint_review, expiry])), validSeconds=240)
    row = db.execute("SELECT hash,expires FROM local_reviews WHERE run=?", (t["run"],)).fetchone()
    check(
        row
        and row["expires"] > now()
        and row["hash"] == fingerprint_review
        and args.confirm == digest(encode([fingerprint_review, row["expires"]])),
        "conflict",
    )
    check(db.execute("SELECT count(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32, "busy")
    # Only a bounded account of the previous run goes to the configured model.
    # Never re-submit previous user input, queued guidance or tool requests as actions.
    context = dict(
        previousGoal=t["prompt"][:4096],
        partialAnswer=t["output"][-4096:],
        activities=[dict(tool=a["toolName"], state=a["state"]) for a in t["activities"][-32:]],
        changes=[dict(path=e["path"], status=e["version"]) for e in report["changes"][-16:]],
        unknownEffects=len(report["unknownEffects"]),
    )
    new = dict(
        id=uid(),
        peer="local",
        grantPeer=owner(t),
        localOnly=True,
        modelBinding=models.for_task(db, t)["binding"],
        source=source,
        reviewDigest=fingerprint_review,
        project=t["project"],
        grant=t["grant"],
        run=uid(),
        phase="queued",
        version=0,
        started=now(),
        prompt=text(instruction, 16384),
        context=context,
        output="",
        activities=[],
        queue=[],
        effectLog=1,
    )
    if task_mode != "agent":
        new["taskMode"] = task_mode
        if task_mode == "plan" and t.get("plan"):
            context["previousPlan"] = t["plan"][:4096]
    save(db, new)
    receipt = dict(operationID=args.id, state="accepted", conversationID=new["id"], runID=new["run"])
    db.execute("INSERT INTO local_ops VALUES(?,?,?,?)", (args.id, t["run"], fingerprint, encode(receipt)))
    db.execute("DELETE FROM local_reviews WHERE run=?", (t["run"],))
    return dict(receipt=receipt)
