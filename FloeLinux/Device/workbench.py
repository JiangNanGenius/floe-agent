# SPDX-License-Identifier: MPL-2.0
"""Local workbench scope. No endpoint can authenticate as this principal."""

import re
import sys
from pathlib import Path

from continuation import access_task, cancel_private, replay, tables
from store import Reject, check, decode, digest, encode, now, text, uid
from tasks import control, fields, load, save

LOCAL = "workbench"
ACTIONS = ("web", "ui-grant", "ui-revoke", "ui-review", "ui-answer")


def arguments(sub):
    w = sub.add_parser("web", help="Browser access / 浏览器访问", allow_abbrev=False)
    w.add_argument("setting", choices=["status", "pair", "on", "off", "auto"])
    for op in ACTIONS[1:]:
        p = sub.add_parser(op, allow_abbrev=False)
        if op in ("ui-grant", "ui-revoke"):
            p.add_argument("--project", required=True, type=uid)
            if op == "ui-grant":
                p.add_argument("--workspace", required=True, type=Path)
                p.add_argument("--name", required=True)
                p.add_argument("--files", action="store_true")
        else:
            for key in ("task", "run", "id"):
                p.add_argument("--" + key, required=True, type=uid)
            if op == "ui-review":
                p.add_argument("--call", required=True, type=uid)
                p.add_argument("--decision", choices=["allow", "deny"], required=True)
            else:
                p.add_argument("--request", required=True, type=uid)


def cli(store, a, query):
    if a.action == "web":
        if a.setting == "pair":
            check(sys.stdout.isatty(), "terminalRequired")
        if a.setting in ("on", "off", "auto"):
            with store.tx() as db:
                preference(db, a.setting)
        try:
            return query(store, action="web", mode=a.setting)
        except (FileNotFoundError, ConnectionRefusedError):
            check(a.setting != "pair", "unavailable")
            with store.tx() as db:
                return dict(online=False, enabled=False, preference=preference(db))
    if a.action == "ui-grant":
        with store.tx() as db:
            grant = store.grant(db, LOCAL, a.project, a.name, a.workspace, a.files, False, workbench=True)
            return dict(projectID=a.project, grantID=grant)
    if a.action == "ui-revoke":
        with store.tx() as db:
            check(
                db.execute("DELETE FROM grants WHERE peer=? AND project=?", (LOCAL, a.project)).rowcount,
                "notShared",
            )
            return dict(ok=True)
    answer = text(sys.stdin.buffer.read(8193).decode(), 8192) if a.action == "ui-answer" else None
    return resolve(store, vars(a), answer)


def preference(db, value=None):
    db.execute("CREATE TABLE IF NOT EXISTS browser(id INTEGER PRIMARY KEY,mode TEXT)")
    if value:
        check(value in ("on", "off", "auto"))
        db.execute("INSERT OR REPLACE INTO browser VALUES(1,?)", (value,))
    row = db.execute("SELECT mode FROM browser WHERE id=1").fetchone()
    return row[0] if row else "auto"


def get_task(store, db, cid):
    t = load(db, uid(cid), LOCAL, local=True)
    check(t.get("localOnly") and t.get("workbench"), "notShared")
    access_task(store, db, t)
    return t


def resolve(store, a, answer):
    # Native desktop and local CLI only. No corresponding HTTP endpoint.
    with store.tx() as db:
        t = get_task(store, db, a["task"])
        check(t["run"] == uid(a["run"]), "notShared")
        op = uid(a["id"])
        fingerprint = digest(
            encode(["resolve", t["run"], a.get("call"), a.get("request"), a.get("decision"), answer])
        )
        tables(db)
        prev = replay(db, op, fingerprint)
        if prev:
            return prev
        ref = dict(conversationID=t["id"], runID=t["run"])
        cmd = dict(operationID=op, version=1)
        if answer is not None:
            q = t.get("card", {}).get("pendingQuestion")
            check(q and q["requestID"] == uid(a["request"]), "conflict")
            item = q["questions"][0]
            cmd.update(
                operation="answerQuestion",
                target=dict(
                    **ref,
                    requestID=q["requestID"],
                    questionID=item["questionID"],
                    expectedRevision=item["revision"],
                ),
                answer=dict(selectedOptionIDs=[], freeText=text(answer, 8192)),
            )
        else:
            check(a["decision"] in ("allow", "deny"))
            cmd.update(
                **ref,
                operation="resolveApproval",
                callID=uid(a["call"]),
                decision=dict(allow=a["decision"] == "allow"),
            )
        receipt = control(db, t, cmd, op)
        db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(receipt)))
        return dict(receipt=receipt)


def view(t, brief=False):
    status = {"blocked": "failed", "cancelling": "running"}.get(t["phase"], t["phase"])
    item = dict(
        id=t["id"],
        projectID=t["grant"],
        title=t["prompt"].strip()[:96],
        status=status,
        canStop=t["phase"] in ("queued", "running", "waiting"),
    )
    if not brief:
        item.update(prompt=t["prompt"], answer=t["output"])
        # Leave room for the local framing limit, including JSON escaping.
        if len(encode(item)) > 950000:
            item["answer"] = t["output"][:120000]
            item["notice"] = (
                "Partial response. Use device inspect for the full text. / 仅显示部分内容，请在本机查看完整结果。"
            )
    return item


def state(store, db, native=False, target=None):
    cfg = store.config(db)
    result = dict(platform="linux", device=cfg["name"], projects=[], tasks=[])
    if not cfg.get("model") or not cfg.get("baseUrl"):
        result["notice"] = "Model not configured / 尚未配置模型"
    elif not cfg["executor"]:
        result["notice"] = "Executor off / 执行服务未开启"
    else:
        for row in db.execute("SELECT * FROM grants WHERE peer=? ORDER BY name", (LOCAL,)):
            try:
                store.access(db, LOCAL, row["project"], row["grantID"], workbench=True)
            except Reject:
                continue
            result["projects"].append(dict(id=row["grantID"], name=row["name"]))
        if not result["projects"]:
            result["notice"] = "Authorize a project with device ui-grant / 请在本机用 device ui-grant 授权项目"
        valid = {p["id"] for p in result["projects"]}
        for row in db.execute(
            "SELECT body FROM tasks JOIN grants USING(peer,project,grantID) WHERE peer=? ORDER BY updated DESC LIMIT 100",
            (LOCAL,),
        ):
            t = decode(row[0])
            if t.get("workbench") and t["grant"] in valid:
                if native and (not target or target == t["id"]) and "card" in t and t["phase"] == "waiting":
                    return dict(task=t["id"], run=t["run"], card=t["card"])
                result["tasks"].append(view(t, True))
    return {} if native else result


def create(store, db, data):
    fields(data, "projectID operationID text")
    grant = uid(data["projectID"])
    op = uid(data["operationID"])
    prompt = text(data["text"], 16384)
    row = db.execute("SELECT project FROM grants WHERE peer=? AND grantID=?", (LOCAL, grant)).fetchone()
    check(row, "notShared")
    project = row["project"]
    store.access(db, LOCAL, project, grant, workbench=True)
    fingerprint = digest(encode(["workbench", grant, prompt]))
    tables(db)
    previous = replay(db, op, fingerprint)
    if previous:
        return get_task(store, db, previous["receipt"]["task"])
    check(db.execute("SELECT count(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32, "busy")
    t = dict(
        id=uid(),
        run=uid(),
        project=project,
        grant=grant,
        peer=LOCAL,
        grantPeer=LOCAL,
        workbench=True,
        localOnly=True,
        version=0,
        phase="queued",
        started=now(),
        prompt=prompt,
        output="",
        activities=[],
        queue=[],
        effectLog=1,
    )
    save(db, t)
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(dict(task=t["id"]))))
    return t


def api(store, method, path, body):
    with store.tx() as db:
        if method == "GET" and path == "/api/state":
            return state(store, db)
        if method == "POST" and path == "/api/tasks":
            return view(create(store, db, body))
        match = re.fullmatch(r"/api/tasks/([0-9a-fA-F-]{36})(/stop)?", path)
        check(match and method == ("POST" if match[2] else "GET"), "notFound")
        t = get_task(store, db, match[1])
        if match[2]:
            fields(body, "operationID")
            cancel_private(db, t, uid(body["operationID"]))
        return view(t)
