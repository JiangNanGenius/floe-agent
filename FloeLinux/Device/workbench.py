# SPDX-License-Identifier: MPL-2.0
"""Local workbench scope. No endpoint can authenticate as this principal."""

import re
import sys
from pathlib import Path

from continuation import access_task, cancel_private, replay, tables
import models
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
            store.forget_drafts(db, a.project)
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


def draft(store, project, task, change=None, *, assign=None):
    """Private GTK drafts. Scope keys are grant IDs, never display names or paths."""
    with store.tx() as db:
        if project:
            row = db.execute(
                "SELECT project FROM grants WHERE grantID=? AND peer=?", (uid(project), LOCAL)
            ).fetchone()
            check(row, "notShared")
            store.access(db, LOCAL, row["project"], project, workbench=True)
        if task:
            check(get_task(store, db, task)["grant"] == project, "notShared")
        db.execute(
            "CREATE TABLE IF NOT EXISTS desktop_drafts(grantID TEXT, task TEXT, revision TEXT, body BLOB, "
            "PRIMARY KEY(grantID,task))"
        )
        key = (project or "", task or "")
        row = db.execute("SELECT revision,body FROM desktop_drafts WHERE grantID=? AND task=?", key).fetchone()
        if assign:
            check(
                project
                and not task
                and (not row or not any(decode(row["body"]).get(k) for k in ("content", "files"))),
                "conflict",
            )
            source = db.execute("SELECT revision,body FROM desktop_drafts WHERE grantID='' AND task=''").fetchone()
            check(source and source["revision"] == assign, "conflict")
            db.execute("DELETE FROM desktop_drafts WHERE grantID='' AND task=''")
            db.execute("INSERT OR REPLACE INTO desktop_drafts VALUES(?,?,?,?)", (*key, uid(), source["body"]))
            return
        if change is None:
            if not row:
                return dict(revision=None, content="", anchor=0, cursor=0, operationID=uid())
            return dict(revision=row["revision"], **decode(row["body"]))
        check(change["revision"] == (row["revision"] if row else None), "conflict")
        check(len(change["content"].encode()) <= 1048576, "tooLarge")
        revision = uid()
        body = {k: change[k] for k in ("content", "anchor", "cursor", "operationID")}
        body.update(files=change.get("files", []), mode=change.get("mode", "enqueue"))
        db.execute("INSERT OR REPLACE INTO desktop_drafts VALUES(?,?,?,?)", (*key, revision, encode(body)))
        return dict(revision=revision, **body)


def sent(db, grant, task, operation):
    # Consume only the exact draft sent. Later edits and unrelated slots must survive.
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_drafts'").fetchone():
        key = (grant, task)
        row = db.execute("SELECT body FROM desktop_drafts WHERE grantID=? AND task=?", key).fetchone()
        if row and decode(row[0])["operationID"] == operation:
            db.execute("DELETE FROM desktop_drafts WHERE grantID=? AND task=?", key)


def guide(store, req):
    """Native composer only. Bind input to the original task and grant even on retry."""
    with store.tx() as db:
        t = get_task(store, db, req["task"])
        check(t["grant"] == uid(req["projectID"]), "notShared")
        op = uid(req["operationID"])
        content = text(req["text"], 16384)
        fingerprint = digest(encode(["guide", t["grant"], t["id"], t["run"], content]))
        tables(db)
        if not replay(db, op, fingerprint):
            cmd = dict(
                version=1, operation="steer", operationID=op, conversationID=t["id"], runID=t["run"], text=content
            )
            receipt = control(db, t, cmd, op)
            db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(receipt)))
            sent(db, t["grant"], t["id"], op)
        return view(t)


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
            if not item["allowsFreeText"]:
                choices = [choice["title"] for choice in item["options"]]
                multiple = item["selectionMode"] == "multiple"
                if type(answer) is str and answer not in choices and (multiple or item.get("allowNote")):
                    answer = decode(answer.encode())
                if type(answer) is dict:
                    fields(answer, "selected", "note")
                    selected = answer["selected"]
                    check(type(selected) is list and 1 <= len(selected) <= (len(choices) if multiple else 1))
                    check(all(value in choices for value in selected) and len(set(selected)) == len(selected))
                    note = answer.get("note", "")
                    check(type(note) is str and (not note or item.get("allowNote") and text(note, 2048)))
                    answer = (
                        encode(dict(selected=selected, note=note)).decode() if multiple or note else selected[0]
                    )
                else:
                    check(answer in choices, "conflict")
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


def state(store, db, native=False, target=None, project=None, desktop=False):
    cfg = models.current(db)
    result = dict(platform="linux", device=cfg["name"], projects=[], tasks=[])
    if desktop:
        result["modelBinding"] = cfg["binding"]
        result["setup"] = not (
            cfg["executor"] and cfg.get("model") and cfg.get("baseUrl") and models.available(store, cfg)
        )
    if not cfg.get("model") or not cfg.get("baseUrl"):
        result["notice"] = "Model not configured / 尚未配置模型"
    elif not cfg["executor"]:
        result["notice"] = "Executor off / 执行服务未开启"
    else:
        if not models.available(store, cfg):
            result["notice"] = "Sign in on the desktop / 请在桌面重新输入密钥"
        for row in db.execute("SELECT * FROM grants WHERE peer=? ORDER BY name", (LOCAL,)):
            try:
                store.access(db, LOCAL, row["project"], row["grantID"], workbench=True)
            except Reject:
                continue
            result["projects"].append(dict(id=row["grantID"], name=row["name"]))
            if desktop:
                result["projects"][-1]["folder"] = row["root"]
                result["projects"][-1]["files"] = bool(row["files"])
        if not result["projects"]:
            result["notice"] = "Authorize a project with device ui-grant / 请在本机用 device ui-grant 授权项目"
        valid = {p["id"] for p in result["projects"]}
        priority = (
            "CASE WHEN phase IN ('waiting','running','queued','cancelling') THEN 0 ELSE 1 END,"
            if desktop or native
            else ""
        )
        for row in db.execute(
            "SELECT body FROM tasks JOIN grants USING(peer,project,grantID) WHERE peer=? ORDER BY "
            + priority
            + "updated DESC LIMIT 100",
            (LOCAL,),
        ):
            t = decode(row[0])
            if t.get("workbench") and t["grant"] in valid:
                if native and (not target or target == t["id"]) and (not project or project == t["grant"]):
                    if "card" in t and t["phase"] == "waiting":
                        return dict(
                            task=t["id"],
                            run=t["run"],
                            project=t["grant"],
                            title=view(t, True)["title"],
                            card=t["card"],
                        )
                if desktop and t.get("nextTask"):
                    continue
                brief = view(t, True)
                if desktop:
                    brief.update(thread=t.get("thread", t["id"]), title=t.get("threadTitle", brief["title"]))
                    brief["run"] = t["run"]
                    brief["needsReview"] = t["phase"] in ("blocked", "failed", "interrupted") or bool(
                        t.get("uncertain") or (not brief["canStop"] and (t.get("backlog") or t.get("queue")))
                    )
                    if t["phase"] == "waiting":
                        brief["pending"] = "question" if "pendingQuestion" in t["card"] else "approval"
                    if t["phase"] == "cancelling":
                        brief["stopping"] = True
                result["tasks"].append(brief)
    return {} if native else result


def create(store, db, data, *, attachments=None, verify=None, expected_model=None):
    fields(data, "projectID operationID text")
    grant = uid(data["projectID"])
    op = uid(data["operationID"])
    prompt = text(data["text"], 16384)
    row = db.execute("SELECT project FROM grants WHERE peer=? AND grantID=?", (LOCAL, grant)).fetchone()
    check(row, "notShared")
    project = row["project"]
    permission = store.access(db, LOCAL, project, grant, workbench=True)
    fingerprint = digest(encode(["workbench", grant, prompt] + ([attachments] if attachments else [])))
    tables(db)
    previous = replay(db, op, fingerprint)
    if previous:
        return get_task(store, db, previous["receipt"]["task"])
    cfg = models.current(db)
    check(expected_model is None or expected_model == cfg["binding"], "conflict")
    check(models.available(store, cfg), "unavailable")
    if attachments is not None:
        verify(permission, attachments)
    check(db.execute("SELECT count(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32, "busy")
    t = dict(
        id=uid(),
        run=uid(),
        project=project,
        grant=grant,
        peer=LOCAL,
        grantPeer=LOCAL,
        workbench=True,
        modelBinding=cfg["binding"],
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
    if attachments:
        t["attachments"] = attachments
    save(db, t)
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(dict(task=t["id"]))))
    sent(db, grant, "", op)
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
