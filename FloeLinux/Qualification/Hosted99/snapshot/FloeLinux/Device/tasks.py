# SPDX-License-Identifier: MPL-2.0
"""Device Task v2 and v1 projections. SQLite commits precede model/tool dispatch."""

import base64

import models
import follow
from files import read_file
from store import Reject, check, decode, digest, encode, now, text, uid

ACTIVE = ("queued", "running", "waiting", "cancelling")


def fields(obj, required, optional=""):
    check(type(obj) is dict and set(required.split()) <= set(obj) <= set((required + " " + optional).split()))


def fingerprint_request(req):
    """Only protocol UUIDs are case-insensitive. Tool and question IDs are opaque."""
    msg = dict(req)
    for key in ("operationID", "grantID", "projectID"):
        msg[key] = uid(req[key])
    if msg["operation"] == "followStart" and msg.get("once") is False:
        msg.pop("once")
    if msg["operation"] == "followControl":
        msg["planID"] = uid(msg["planID"])
    if msg["operation"] == "control":
        command = req["command"].copy()
        command["operationID"] = uid(command["operationID"])
        if command["operation"] == "answerQuestion":
            target = command["target"] = command["target"].copy()
        else:
            target = command
        for key in ("conversationID", "runID"):
            target[key] = uid(target[key])
        msg["command"] = command
    return digest(encode(msg))


def load(db, cid, peer, grant=None, *, local=False):
    row = db.execute("SELECT * FROM tasks WHERE id=? AND peer=?", (cid, peer)).fetchone()
    check(row and (grant is None or row["grantID"] == grant), "notShared")
    task = decode(row["body"])
    check(local or not task.get("localOnly"), "notShared")
    return task


def save(db, t):
    t["version"] += 1
    t["updated"] = now()
    db.execute(
        "INSERT OR REPLACE INTO tasks VALUES(?,?,?,?,?,?,?,?)",
        (t["id"], t["peer"], t["project"], t["grant"], t["run"], t["phase"], t["updated"], encode(t)),
    )


def detail(t):
    active = t["phase"] in ACTIVE
    d = dict(
        conversationID=t["id"],
        title=t["prompt"].strip().encode()[:128].decode(errors="ignore"),
        version=t["version"],
        fetchedAt=now(),
    )
    if active:
        phase = {"queued": "launched", "cancelling": "cancelling"}.get(t["phase"], "running")
        answer = t["output"].encode()
        d["run"] = dict(
            runID=t["run"],
            startedAt=t["started"],
            phase=phase,
            prompt=t["prompt"],
            answerText=answer[:131072].decode(errors="ignore"),
            reasoningText="",
            answerTruncated=len(answer) > 131072,
            reasoningTruncated=False,
            awaitingModel=t["phase"] == "running",
            stopping=phase == "cancelling",
            toolActivities=t["activities"][-50:],
            queuedInputs=t["queue"],
        )
        if t["phase"] == "waiting":
            d.update(t["card"])
    else:
        d["lastTerminal"] = dict(
            runID=t["run"], conversationID=t["id"], outcome=t["phase"], confirmed=True, finishedAt=t["updated"]
        )
    return d


def finish(db, t, phase):
    t["phase"] = phase
    t.pop("answerJob", None)
    if phase != "failed":
        t.pop("nativeInput", None)
    for key in ("card", "expires", "decision"):
        t.pop(key, None)
    save(db, t)
    if "stop" in t:
        opid = t["stop"]
        response = dict(
            version=1, kind="stop", stop=dict(operationID=opid, accepted=True, terminal=detail(t)["lastTerminal"])
        )
        receipt = dict(
            operationID=opid, state="accepted", conversationID=t["id"], runID=t["run"], response=response
        )
        if t.get("localOnly"):
            db.execute("UPDATE local_ops SET receipt=? WHERE id=?", (encode(receipt), opid))
        else:
            db.execute("UPDATE receipts SET body=? WHERE peer=? AND id=?", (encode(receipt), t["peer"], opid))


def control(db, t, cmd, opid):
    check(type(cmd["version"]) is int and cmd["version"] == 1 and uid(cmd["operationID"]) == opid)
    op = cmd["operation"]
    target = cmd["target"] if op == "answerQuestion" else cmd
    check(uid(target["conversationID"]) == t["id"] and uid(target["runID"]) == t["run"], "notShared")
    prefix = "version operation operationID conversationID runID "
    live = t["phase"] in ("queued", "running", "waiting")
    response = dict(operationID=opid)
    card = t.get("card", {}) if t["phase"] == "waiting" else {}
    if op in ("resolveApproval", "answerQuestion", "cancelQuestion") and "expires" in t:
        check(now() < t["expires"], "conflict")
    if op == "stop":
        fields(cmd, prefix)
        kind = "stop"
        response["accepted"] = live
        if live:
            t["phase"] = "cancelling"
            t["stop"] = opid
        if t["phase"] not in ACTIVE:
            response["terminal"] = detail(t)["lastTerminal"]
    elif op == "steer":
        fields(cmd, prefix + "text")
        kind = "steer"
        check(live and len(t["queue"]) < 20, "busy")
        t["queue"].append(dict(id=opid, text=text(cmd["text"], 16384), isGuidance=True))
        response.update(accepted=True, queuedInputID=opid, promoted=False)
    elif op == "resolveApproval":
        fields(cmd, prefix + "callID decision")
        fields(cmd["decision"], "allow")
        check(type(cmd["decision"]["allow"]) is bool)
        check(card.get("pendingApproval", {}).get("callID") == text(cmd["callID"]), "conflict")
        kind = "approval"
        t.update(phase="running", decision=cmd["decision"]["allow"])
        response["resolution"] = "accepted"
    elif op in ("answerQuestion", "cancelQuestion"):
        q = card.get("pendingQuestion")
        check(q and text(target["requestID"]) == q["requestID"], "conflict")
        kind = "question"
        if op == "answerQuestion":
            fields(cmd, "version operation operationID target answer")
            fields(target, "requestID questionID conversationID runID expectedRevision")
            item = q["questions"][0]
            check(
                text(target["questionID"]) == item["questionID"]
                and type(target["expectedRevision"]) is int
                and target["expectedRevision"] == item["revision"],
                "conflict",
            )
            fields(cmd["answer"], "selectedOptionIDs freeText")
            check(cmd["answer"]["selectedOptionIDs"] == [])
            t["decision"] = text(cmd["answer"]["freeText"], 8192)
        else:
            fields(cmd, prefix + "requestID")
            t["decision"] = False
        t["phase"] = "running"
        response.update(accepted=True, alreadySettled=False)
    else:
        raise Reject("invalidResponse")
    save(db, t)
    return {"version": 1, "kind": kind, kind: response}


class Tasks:
    def __init__(self, store):
        self.store = store

    def handle(self, peer, req, legacy=False, *, connection_epoch=None):
        with self.store.tx() as db:
            trusted = self.store.peer(db, peer)
            cfg = self.store.config(db)
            check(cfg["executor"], "notShared")
            op = req["operation"]
            check(type(req["version"]) is int and req["version"] == (1 if legacy else 2), "unsupportedVersion")
            if legacy:
                check(trusted["remote"], "notShared")
                if op in ("listTasks", "listPage", "taskDetail"):
                    return self.legacy_read(db, peer, req)
                cid = uid((req["target"] if op == "answerQuestion" else req)["conversationID"])
                t = load(db, cid, peer)
                req = dict(
                    version=2,
                    operation="control",
                    command=req,
                    operationID=req["operationID"],
                    grantID=t["grant"],
                    projectID=t["project"],
                )
                op = "control"
            if op == "directory":
                fields(req, "version operation")
                projects = []
                for row in db.execute("SELECT * FROM grants WHERE peer=? ORDER BY project", (peer,)):
                    try:
                        self.store.access(db, peer, row["project"], row["grantID"])
                    except Reject:
                        continue
                    projects.append(
                        dict(
                            projectID=row["project"],
                            grantID=row["grantID"],
                            name=row["name"],
                            files=bool(row["files"]),
                            **({"followVersion": 1} if row["files"] else {}),
                        )
                    )
                check(projects or trusted["remote"], "notShared")
                return dict(version=2, operation=op, projects=projects)
            project, grant = uid(req["projectID"]), uid(req["grantID"])
            access = self.store.access(db, peer, project, grant)
            result = dict(version=2, operation=op)
            prefix = "version operation projectID grantID "
            if op in follow.OPS:
                if connection_epoch is not None:
                    check(trusted["epoch"] == connection_epoch, "notShared")
                outcome = follow.handle(
                    db, access, req, fields, fingerprint_request(req) if op in follow.MUTATIONS else None
                )
                if outcome is follow.REJECTED_RESUME:
                    # BEGIN IMMEDIATE also protects the plan revision and operation ID.
                    # Never report this conflict before the rejection is durable.
                    check(self.store.access(db, peer, project, grant)["files"] == 1, "notShared")
                    db.commit()
                    raise Reject("conflict")
                result.update(outcome)
            elif op in ("progress", "result"):
                t = load(db, uid(req["conversationID"]), peer, grant)
                if op == "progress":
                    fields(req, prefix + "conversationID", "after")
                    cursor = "c" + str(t["version"])
                    changed = "after" not in req or text(req["after"], 160) != cursor
                    result.update(nextCursor=cursor, changed=changed)
                    if changed:
                        result["detail"] = detail(t)
                else:
                    fields(req, prefix + "conversationID runID offset", "path")
                    check(uid(req["runID"]) == t["run"], "notShared")
                    check(t["phase"] == "completed", "busy")
                    try:
                        data = read_file(access, req["path"]) if "path" in req else t["output"].encode()
                    except OSError:
                        raise Reject("notShared")
                    offset = req["offset"]
                    check(type(offset) is int and 0 <= offset <= len(data))
                    block = data[offset : offset + 393216]
                    result.update(
                        offset=offset,
                        size=len(data),
                        digest=digest(data),
                        bytes=base64.b64encode(block).decode(),
                        hasMore=offset + len(block) < len(data),
                    )
            else:
                check(op in ("receipt", "create", "control"))
                fields(req, prefix + "operationID " + {"create": "text", "control": "command", "receipt": ""}[op])
                opid = uid(req["operationID"])
                record = db.execute("SELECT * FROM receipts WHERE peer=? AND id=?", (peer, opid)).fetchone()
                fingerprint = fingerprint_request(req)
                if record:
                    check(record["grantID"] == grant, "notShared")
                    check(op == "receipt" or record["hash"] == fingerprint, "conflict")
                    receipt = decode(record["body"])
                elif op == "receipt":
                    receipt = dict(operationID=opid, state="unknown")
                else:
                    if op == "create":
                        prompt = text(req["text"], 65536)
                        check(cfg.get("model") and cfg.get("baseUrl"), "unavailable")
                        check(
                            db.execute("SELECT COUNT(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32,
                            "busy",
                        )
                        t = dict(
                            id=uid(),
                            peer=peer,
                            project=project,
                            grant=grant,
                            run=uid(),
                            modelBinding=models.current(db, False)["binding"],
                            phase="queued",
                            version=0,
                            started=now(),
                            prompt=prompt,
                            effectLog=1,
                            output="",
                            activities=[],
                            queue=[],
                        )
                    else:
                        cmd = req["command"]
                        target = cmd["target"] if cmd["operation"] == "answerQuestion" else cmd
                        t = load(db, uid(target["conversationID"]), peer, grant)
                    receipt = dict(operationID=opid, state="pending", conversationID=t["id"], runID=t["run"])
                    db.execute(
                        "INSERT INTO receipts VALUES(?,?,?,?,?)", (peer, opid, grant, fingerprint, encode(receipt))
                    )
                    # No external effect before this commit. A crash after it leaves a non-replayable pending receipt.
                    db.commit()
                    db.execute("BEGIN IMMEDIATE")
                    self.store.access(db, peer, project, grant)
                    if legacy:
                        check(self.store.peer(db, peer)["remote"], "notShared")
                    if op == "create":
                        save(db, t)
                    else:
                        t = load(db, t["id"], peer, grant)
                        try:
                            receipt["response"] = control(db, t, cmd, opid)
                        except (KeyError, TypeError, ValueError, Reject) as error:
                            receipt["state"] = "rejected"
                            db.execute(
                                "UPDATE receipts SET body=? WHERE peer=? AND id=?", (encode(receipt), peer, opid)
                            )
                            db.commit()
                            if isinstance(error, Reject):
                                raise
                            raise Reject("invalidResponse")
                    if op == "control" and t.get("stop") == opid:
                        receipt = dict(operationID=opid, state="pending")
                    else:
                        receipt["state"] = "accepted"
                    db.execute("UPDATE receipts SET body=? WHERE peer=? AND id=?", (encode(receipt), peer, opid))
                if legacy:
                    if receipt["state"] == "pending" and req["command"]["operation"] == "stop":
                        return dict(version=1, kind="stop", stop=dict(operationID=opid, accepted=True))
                    check("response" in receipt, "busy")
                    return receipt["response"]
                result["receipt"] = receipt
            self.store.access(db, peer, project, grant)
            return result

    def legacy_read(self, db, peer, req):
        if req["operation"] == "taskDetail":
            t = load(db, uid(req["conversationID"]), peer)
            self.store.access(db, peer, t["project"], t["grant"])
            return dict(version=1, kind="taskDetail", detail=detail(t))
        offset = req.get("offset", 0)
        check(type(offset) is int and 0 <= offset <= 10000)
        items = []
        for row in db.execute(
            "SELECT body FROM tasks JOIN grants USING(peer,grantID) WHERE peer=? ORDER BY updated DESC LIMIT 10000",
            (peer,),
        ):
            t = decode(row[0])
            if t.get("localOnly"):
                continue
            try:
                self.store.access(db, peer, t["project"], t["grant"])
            except Reject:
                continue
            d = detail(t)
            items.append(
                dict(
                    conversationID=t["id"],
                    title=d["title"],
                    isRunning=t["phase"] in ACTIVE,
                    runID=t["run"],
                    stopping=t["phase"] == "cancelling",
                    updatedAt=t["updated"],
                    hasPendingApproval="pendingApproval" in d,
                    hasPendingQuestion="pendingQuestion" in d,
                )
            )
        check(offset <= len(items))
        if req["operation"] == "listTasks":
            return dict(version=1, kind="taskList", tasks=items[:200])
        return dict(
            version=1,
            kind="taskPage",
            page=dict(
                offset=offset,
                totalCount=len(items),
                hasMore=offset + 200 < len(items),
                tasks=items[offset : offset + 200],
            ),
        )
