# SPDX-License-Identifier: MPL-2.0
"""Local workbench scope. No endpoint can authenticate as this principal."""

from contextlib import nullcontext
import re
import sys
from pathlib import Path

from continuation import access_task, cancel_private, replay, tables
import conversation_mode as modes
import goal
import models
import reasoning
import library
import web_scope
from store import Reject, check, decode, digest, encode, now, text, uid
from tasks import control, fields, load, save

LOCAL = "workbench"
ACTIONS = ("web", "web-project", "ui-grant", "ui-revoke", "ui-review", "ui-answer")


def arguments(sub):
    w = sub.add_parser("web", help="Browser access / 浏览器访问", allow_abbrev=False)
    w.add_argument("setting", choices=["status", "pair", "on", "off", "auto"])
    for op in ACTIONS[1:]:
        p = sub.add_parser(op, allow_abbrev=False)
        if op == "web-project":
            p.add_argument("--project", required=True, type=uid)
            p.add_argument("--access", required=True, choices=["off", "text", "files"])
        elif op in ("ui-grant", "ui-revoke"):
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
    if a.action == "web-project":
        with store.tx() as db:
            row = db.execute("SELECT grantID FROM grants WHERE peer=? AND project=?", (LOCAL, a.project)).fetchone()
            check(row and a.access in ("text", "files", "off"), "notShared")
            web_scope.change(db, row["grantID"], a.access != "off", a.access == "files")
            return dict(projectID=a.project, access=a.access)
    if a.action == "ui-grant":
        with store.tx() as db:
            grant = store.grant(db, LOCAL, a.project, a.name, a.workspace, a.files, False, workbench=True)
            web_scope.change(db, grant, True, a.files)
            return dict(projectID=a.project, grantID=grant)
    if a.action == "ui-revoke":
        with store.tx() as db:
            web_scope.table(db)
            db.execute("DELETE FROM web_projects WHERE grantID IN "
                       "(SELECT grantID FROM grants WHERE peer=? AND project=?)", (LOCAL, a.project))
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


# The previous per-project row (grant, "") remains untouched until the user
# explicitly restores it. New home text never contains attachment metadata.
FILES = "@files"


def _read(db, scope, task):
    row = db.execute(
        "SELECT revision,body FROM desktop_drafts WHERE grantID=? AND task=?", (scope, task)
    ).fetchone()
    return dict(revision=row["revision"], **decode(row["body"])) if row else None


def _put(db, scope, task, body):
    db.execute("INSERT OR REPLACE INTO desktop_drafts VALUES(?,?,?,?)", (scope, task, uid(), encode(body)))


def _remove(db, scope, task):
    db.execute("DELETE FROM desktop_drafts WHERE grantID=? AND task=?", (scope, task))


def draft_table(db):
    db.execute(
        "CREATE TABLE IF NOT EXISTS desktop_drafts(grantID TEXT, task TEXT, revision TEXT, body BLOB, "
        "PRIMARY KEY(grantID,task))"
    )


def accepts_files(db, task):
    """A new file may only enter a current local project follow-up."""
    if (not reasoning.local(task) or modes.is_ordinary(task) or task["phase"] != "completed"
            or task.get("nextTask") or task.get("backlog") or task.get("stop") or task.get("answerJob")
            or not models.matches(models.current(db), task)):
        return False
    record = dict(thread=task.get("thread", task["id"]), title="")
    return not library.decorate(db, task, record)["archived"]


def advance_draft(db, parent, child):
    """Only automatic queue delivery can carry an unsent text draft."""
    if not reasoning.local(parent) or modes.mode(parent) not in ("agent", "chat"):
        return
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_drafts' AND type='table'").fetchone():
        return
    key = parent["grant"], parent["id"]
    try:
        row = _read(db, *key)
        if not row or row.get("files") or "run" in row:
            return  # Attachments stay accessible on their original turn.
        fields(row, "revision content anchor cursor operationID", "taskMode mode files chatChoice")
        modes.inherited(parent, row)
    except (Reject, ValueError, TypeError, AttributeError, RecursionError):
        return  # An unreadable draft must not block queue delivery.
    # Preserve the revision for editors still showing the preceding turn.
    # A destination collision keeps both drafts at their original positions.
    db.execute("UPDATE OR IGNORE desktop_drafts SET task=? WHERE grantID=? AND task=?", (child["id"], *key))


def queued_draft_key(store, db, origin, change, snapshot):
    """Resolve a delayed autosave after the worker committed one or more turns."""
    key = origin["grant"], origin["id"]
    if not origin.get("nextTask") or change.get("files") or not reasoning.local(origin):
        return key
    if modes.mode(origin) not in ("agent", "chat") or _read(db, *key):
        return key
    # An unsaved first edit has no revision. Only follow the queue the
    # composer actually saw, never a manual follow-up or another run.
    check(snapshot.get("id") == origin["id"] and snapshot.get("run") == origin["run"], "conflict")
    revision = change["revision"]
    seen = set()
    if not revision:
        if not snapshot.get("pendingActions"):
            return key
        seen = {item["id"] for item in snapshot["backlog"]}
        if origin["nextTask"] not in seen:
            return key
    current = origin
    for _ in range(20):
        nxt = current["nextTask"]
        check(revision or nxt in seen, "conflict")
        child = get_task(store, db, nxt)
        check(child["id"] == nxt and reasoning.local(child) and child.get("previousTask") == current["id"]
              and child.get("thread") == origin.get("thread", origin["id"])
              and child["grant"] == origin["grant"] and child["project"] == origin["project"]
              and modes.mode(child) == modes.mode(origin), "conflict")
        key = child["grant"], child["id"]
        if not child.get("nextTask") or _read(db, *key):
            return key  # draft() still compares the exact revision under this lock.
        current = child
    raise Reject("conflict")


def draft(store, project, task, change=None, *, restore=None, verify=None, db=None, timeout=3, snapshot=None):
    """One home text and selection. Only the selected grant supplies files."""
    with store.tx(timeout=timeout) if db is None else nullcontext(db) as db:
        if project:
            row = db.execute(
                "SELECT project FROM grants WHERE grantID=? AND peer=?", (uid(project), LOCAL)
            ).fetchone()
            check(row, "notShared")
            grant = store.access(db, LOCAL, row["project"], project, workbench=True)
        origin = get_task(store, db, task) if task else None
        if origin:
            check(modes.project_id(origin) == project, "notShared")
            if modes.is_ordinary(origin) and change is not None:
                check(change.get("files", []) == [], "notShared")
        draft_table(db)
        key = (origin["grant"], task) if task else ("", "")
        if origin and change is not None and snapshot is not None:
            key = queued_draft_key(store, db, origin, change, snapshot)
        legacy = _read(db, project, "") if project and not task else None
        if legacy and not (legacy["content"] or legacy.get("files")):
            legacy = None

        def load():
            data = _read(db, *key) or dict(revision=None, content="", anchor=0, cursor=0, operationID=uid())
            data.setdefault("mode", "enqueue")
            data["taskMode"] = modes.mode(origin) if origin else modes.validate(data.get("taskMode", "agent"))
            if not task:
                scoped = _read(db, project, FILES) if project else None
                data.update(
                    files=scoped["files"] if scoped else [], project=project, legacy=legacy and legacy["revision"]
                )
            else:
                data.setdefault("files", [])
                if project:
                    data.update(project=project, task=task)
                    data.setdefault("run", origin["run"])
            return data

        saved = load()
        if change is None and restore is None:
            return saved
        if restore is not None:
            check(legacy and restore["legacy"] == legacy["revision"] and restore["project"] == project, "conflict")
            check(not saved["content"] and not saved["files"], "conflict")
            change = dict(legacy, revision=restore["revision"], project=project, operationID=uid())
            _remove(db, project, "")
            legacy = None
        check(change["revision"] == saved["revision"], "conflict")
        check(len(change["content"].encode()) <= 1048576, "tooLarge")
        body = {k: change[k] for k in ("content", "anchor", "cursor", "operationID")}
        body["taskMode"] = (
            modes.inherited(origin, change)
            if origin else modes.validate(change.get("taskMode", saved["taskMode"]))
        )
        if body["taskMode"] == "chat" and "chatChoice" in change:
            body["chatChoice"] = reasoning.validate_draft(change["chatChoice"])
        if task:
            body["mode"] = change.get("mode", "enqueue")
            files = change.get("files", [])
            if saved["files"] or files:
                check("files" in change and project and change.get("project") == project and change.get("task") == task
                      and change.get("run") == saved["run"], "conflict")
                if files:
                    check(grant["files"] and type(files) is list and len(files) <= 4, "notShared")
                    if any(item not in saved["files"] for item in files):
                        check(saved["run"] == origin["run"] and accepts_files(db, origin), "conflict")
                        from desktop_ops import verify_attachments
                        for item in files:
                            library.excluded(db, grant, item["path"])
                        verify_attachments(grant, files)
                    body.update(files=files, run=saved["run"])
        else:
            check(change["project"] == project, "notShared")
            files = change.get("files", [])
            if files:
                check(project and grant["files"], "notShared")
                _put(db, project, FILES, dict(files=files))
            elif project:
                _remove(db, project, FILES)
        if verify is not None:
            check(project and origin, "notShared")
            verify(db, origin, grant)
        _put(db, *key, body)
        return load()


def consume_home(db, grant, revision, operation, prompt, attachments, task_mode):
    # Check and consume inside the same SQLite transaction as creation. Neither
    # an older window nor a browser request can clear the user's current draft.
    saved = _read(db, "", "")
    scoped = _read(db, grant, FILES)
    check(
        saved
        and saved["revision"] == revision
        and saved["operationID"] == operation
        and saved.get("taskMode", "agent") == task_mode
        and saved["content"] == prompt
        and attachments == (scoped["files"] if scoped else []),
        "conflict",
    )
    _remove(db, "", "")
    _remove(db, grant, FILES)


def sent(db, grant, task, operation, *, files=None):
    # Consume only the exact draft sent. Later edits and unrelated slots must survive.
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_drafts'").fetchone():
        key = (grant, task)
        row = db.execute("SELECT body FROM desktop_drafts WHERE grantID=? AND task=?", key).fetchone()
        saved = decode(row[0]) if row else None
        if saved and saved["operationID"] == operation:
            check(saved.get("files", []) == (files or []), "conflict")
            db.execute("DELETE FROM desktop_drafts WHERE grantID=? AND task=?", key)


def guide(store, req):
    """Native composer only. Bind input to the original task and grant even on retry."""
    with store.tx() as db:
        t = get_task(store, db, req["task"])
        check(not t.get("goal") and not t.get("answerJob"), "conflict")
        modes.require_project(t, req["projectID"])
        if modes.is_ordinary(t):
            check(req.get("files", []) == [], "notShared")
        op = uid(req["operationID"])
        content = text(req["text"], 16384)
        fingerprint = modes.fingerprint(["guide", t["grant"], t["id"], t["run"], content], modes.inherited(t, req))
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
        if "webOrigin" in t:
            web_scope.verify(store, db, t)
        check(t["run"] == uid(a["run"]), "notShared")
        op = uid(a["id"])
        task_mode = modes.inherited(t, a)
        check((task_mode == "agent" and (not modes.is_ordinary(t) or t.get("privateFiles"))) or answer is not None, "notShared")
        fingerprint = modes.fingerprint(
            ["resolve", t["run"], a.get("call"), a.get("request"), a.get("decision"), answer], task_mode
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
        projectID=modes.project_id(t),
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


def activity(store, db, item):
    """Fence desktop navigation to a particular run, including its pending card."""
    t = get_task(store, db, item["id"])
    if "webOrigin" in t:
        web_scope.verify(store, db, t)
    check(t["id"] == item["id"] and t["run"] == item["run"] and not t.get("nextTask")
          and t.get("grantPeer") == t["peer"] == LOCAL and t.get("thread", t["id"]) == item["thread"]
          and modes.project_id(t) == item["projectID"] and not item["archived"], "notShared")
    meta = library.decorate(db, t, dict(thread=item["thread"], title=""))
    check(not meta["archived"] and meta["metadata"] == item["metadata"], "conflict")
    if t["phase"] != item["status"] or "stop" in t or item.get("stopping"):
        return None
    if t["phase"] == "running" and not item.get("pending"):
        return t["run"]
    if t["phase"] == "waiting" and t.get("expires", 0) > now() and "decision" not in t:
        kind = item.get("pending")
        if kind == "question":
            return t["card"].get("pendingQuestion", {}).get("requestID")
        if kind == "approval":
            return t["card"].get("pendingApproval", {}).get("callID")
    return None


def mark_active(store, db, rows, claimed):
    # Read the resident worker's live ownership under its transaction lock.
    # A database phase alone cannot identify a live task after a restart.
    for row in rows:
        if row["id"] in claimed:
            try:
                marker = activity(store, db, row)
            except (Reject, OSError):
                continue
            if marker:
                row["activeHere"] = marker


def desktop_heads(db, valid, *, limit, offset=0, archived=None):
    """Apply the desktop limit to authorized conversation heads, never to individual turns."""
    from conversation_move import eligible

    library.thread_table(db)
    grants = tuple(valid)
    if not grants:
        return []
    markers = ",".join("?" for _ in grants)
    # Sort identifiers only. A long answer must not be copied into the sort buffer.
    rows = db.execute(
        "SELECT t.id, t.grantID FROM tasks t LEFT JOIN desktop_threads d "
        "ON t.grantID=d.grantID AND d.thread=coalesce(json_extract(CAST(t.body AS TEXT),'$.thread'), t.id) "
        f"WHERE t.peer=? AND t.grantID IN ({markers}) "
        "AND (t.grantID=? AND t.project=? OR EXISTS (SELECT 1 FROM grants g WHERE g.peer=t.peer "
        "AND g.grantID=t.grantID AND g.project=t.project)) "
        "AND json_type(CAST(t.body AS TEXT),'$.nextTask') IS NULL "
        "AND json_extract(CAST(t.body AS TEXT),'$.localOnly')=1 "
        "AND json_extract(CAST(t.body AS TEXT),'$.workbench')=1 "
        "AND json_extract(CAST(t.body AS TEXT),'$.grantPeer')=? "
        "AND (? IS NULL OR coalesce(d.archived,0)=?) "
        "ORDER BY t.phase IN ('waiting','running','queued','cancelling') DESC, "
        "coalesce(d.pinned,0) DESC,t.updated DESC,t.id LIMIT ? OFFSET ?",
        (LOCAL, *grants, modes.ORDINARY, modes.ORDINARY, LOCAL, archived, archived, limit, offset),
    )
    heads = []
    for row in rows:
        t = load(db, row["id"], LOCAL, row["grantID"], local=True)
        check(t["id"] == row["id"] and t["grant"] == row["grantID"] and t["peer"] == LOCAL, "notShared")
        brief = view(t, True)
        brief.update(thread=t.get("thread", t["id"]), title=t.get("threadTitle", brief["title"]))
        library.decorate(db, t, brief)
        brief["canMove"] = not brief["archived"] and eligible(t)
        brief["taskMode"] = modes.mode(t)
        brief["run"] = t["run"]
        brief["version"] = t["version"]
        brief["needsReview"] = t["phase"] in ("blocked", "failed", "interrupted") or bool(
            t.get("uncertain") or (not brief["canStop"] and (t.get("backlog") or t.get("queue")))
        )
        brief["goalState"] = goal.state(t)
        if brief["goalState"]:
            brief["needsReview"] = brief["goalState"] in goal.NEEDS_REVIEW
        if t["phase"] == "waiting":
            brief["pending"] = "question" if "pendingQuestion" in t["card"] else "approval"
        if t["phase"] == "cancelling":
            brief["stopping"] = True
        heads.append(brief)
    return heads


def state(store, db, native=False, target=None, project=None, desktop=False, local_ui=False):
    cfg = models.current(db)
    result = dict(platform="linux", device=cfg["name"], projects=[], tasks=[])
    if desktop:
        result["ordinaryTasks"] = True
        result["planExecution"] = True
        result["goalExecution"] = True
        result["bulkArchive"] = True
        result["moveThread"] = True
        result["taskModes"] = list(modes.MODES)
        result["modelBinding"] = cfg["binding"]
        offer = reasoning.describe(store, db, cfg)
        if offer:
            result["reasoning"] = offer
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
        if not (desktop or native or local_ui):
            return web_scope.listing(store, db, result, view)
        for row in db.execute("SELECT * FROM grants WHERE peer=? ORDER BY name", (LOCAL,)):
            try:
                store.access(db, LOCAL, row["project"], row["grantID"], workbench=True)
            except Reject:
                continue
            result["projects"].append(dict(id=row["grantID"], name=row["name"]))
            if desktop:
                result["projects"][-1]["folder"] = row["root"]
                result["projects"][-1]["files"] = bool(row["files"])
        if not result["projects"] and not desktop:
            result["notice"] = "Authorize a project with device ui-grant / 请在本机用 device ui-grant 授权项目"
        valid = {p["id"] for p in result["projects"]}
        if desktop:
            result["tasks"] = desktop_heads(db, valid | {modes.ORDINARY}, limit=100)
            return result
        priority = (
            "CASE WHEN phase IN ('waiting','running','queued','cancelling') THEN 0 ELSE 1 END,"
            if desktop or native
            else ""
        )
        # Preserve the local UI compatibility projection for older native clients.
        legacy_filter = "" if desktop or native else (
            "AND coalesce(json_extract(CAST(body AS TEXT), '$.taskMode'), 'agent')='agent' "
            "AND json_type(CAST(body AS TEXT), '$.sourcePlan') IS NULL "
            "AND json_type(CAST(body AS TEXT), '$.goalLocal') IS NULL "
        )
        for row in db.execute(
            "SELECT tasks.body FROM tasks LEFT JOIN grants USING(peer,project,grantID) "
            "WHERE peer=? AND (grants.grantID IS NOT NULL OR (project=? AND grantID=?)) "
            + legacy_filter + "ORDER BY "
            + priority
            + "updated DESC LIMIT 100",
            (LOCAL, modes.ORDINARY if desktop or native else None, modes.ORDINARY),
        ):
            t = decode(row[0])
            if not (desktop or native) and not legacy_ui_visible(t):
                continue
            if t.get("workbench") and (t["grant"] in valid or (desktop or native) and modes.is_ordinary(t)):
                if native and (not target or target == t["id"]) and (not project or project == modes.project_id(t)):
                    if "card" in t and t["phase"] == "waiting":
                        return dict(
                            task=t["id"],
                            run=t["run"],
                            project=modes.project_id(t),
                            projectID=modes.project_id(t),
                            title=view(t, True)["title"] or t.get("threadTitle", ""),
                            card=t["card"],
                        )
                result["tasks"].append(view(t, True))
    return {} if native else result


def legacy_ui_visible(task):
    return ("sourcePlan" not in task and "goalLocal" not in task
            and not modes.is_ordinary(task) and modes.mode(task) == "agent")


def create(
    store, db, data, *, ordinary=False, attachments=None, verify=None,
    expected_model=None, draft_revision=None, task_mode="agent", web=False, effort_request=None, consent=None, private=False,
):
    modes.validate(task_mode)
    fields(data, "projectID operationID text")
    grant = modes.ORDINARY if ordinary else uid(data["projectID"])
    if web:
        check(not ordinary and task_mode == "agent" and attachments is None and draft_revision is None)
        revision = grant
        grant = web_scope.resolve(store, db, revision)["grantID"]
    op = uid(data["operationID"])
    prompt = text(data["text"], 16384)
    if ordinary:
        check(ordinary is True and data["projectID"] is None and attachments == [], "notShared")
        check(models.current(db)["executor"], "notShared")
        project = modes.ORDINARY
    else:
        row = db.execute("SELECT project FROM grants WHERE peer=? AND grantID=?", (LOCAL, grant)).fetchone()
        check(row, "notShared")
        project = row["project"]
        permission = store.access(db, LOCAL, project, grant, workbench=True)
    payload = ["web", revision, grant, prompt] if web else ["workbench", grant, prompt]
    if private:
        check(private is True and ordinary and task_mode == "agent" and not web)
        payload.append("privateFiles")
    if effort_request is not None:
        check(not web and attachments is not None, "notShared")
        payload.append(["reasoning", expected_model, effort_request["reasoningEffort"]])
    fingerprint = modes.fingerprint(payload + ([attachments] if attachments else []), task_mode)
    tables(db)
    previous = replay(db, op, fingerprint)
    if previous:
        prior = get_task(store, db, previous["receipt"]["task"])
        check(modes.mode(prior) == task_mode and prior["grant"] == grant, "conflict")
        if web:
            web_scope.verify(store, db, prior)
        return prior
    cfg = models.current(db)
    if ordinary:
        check(cfg.get("model") and cfg.get("baseUrl"), "unavailable")
    check(expected_model is None or expected_model == cfg["binding"], "conflict")
    check(models.available(store, cfg), "unavailable")
    if not ordinary and attachments is not None:
        if task_mode != "agent":
            check(type(attachments) is list and len(attachments) <= 4)
            for item in attachments:
                library.excluded(db, permission, text(item["path"], 1024))
        verify(permission, attachments)
    t = queued_task(db, project, grant, prompt, task_mode, cfg["binding"], ordinary)
    if effort_request is not None:
        t.update(reasoning.capture(store, db, effort_request, task_mode))
    if web:
        t["webOrigin"] = web_scope.origin(t, revision)
    if attachments:
        t["attachments"] = attachments
    if attachments is not None and not web and task_mode in ("agent", "chat"):
        t["nativeInput"] = input_stamp(t)
    if private:
        import native_workspace
        t["privateFiles"] = True
        native_workspace.private(store, t, create=True)
    if consent is not None:
        import task_access
        check(not web and not ordinary and attachments is not None, "notShared")
        task_access.consume(db, t, permission, consent)
    save(db, t)
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(dict(task=t["id"]))))
    if draft_revision is not None:
        consume_home(db, grant, draft_revision, op, prompt, attachments, task_mode)
    return t


def input_stamp(t):
    """Bind the submitted native user text before context, files or tools are added."""
    return digest(encode([
        t["id"], t["run"], t.get("thread"), t.get("previousTask"), t["project"], t["grant"],
        t["taskMode"], t["modelBinding"], t["prompt"], t.get("attachments", []),
        *([t["reasoningEffort"]] if "reasoningEffort" in t else []),
    ]))


def queued_task(db, project, grant, prompt, task_mode, model_binding, ordinary):
    """Construct a first turn after the caller validated its native or browser request."""
    check(db.execute("SELECT count(*) FROM tasks WHERE phase='queued'").fetchone()[0] < 32, "busy")
    t = dict(
        id=uid(),
        run=uid(),
        project=project,
        grant=grant,
        peer=LOCAL,
        grantPeer=LOCAL,
        workbench=True,
        taskMode=task_mode,
        modelBinding=model_binding,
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
    if ordinary:
        t["ordinary"] = True
    return t


def api(store, method, path, body, *, native=False):
    with store.tx() as db:
        if method == "GET" and path == "/api/state":
            return state(store, db, local_ui=native)
        if method == "POST" and path == "/api/tasks":
            t = create(store, db, body, web=not native)
            return view(t) if native else dict(view(t), projectID=t["webOrigin"]["revision"])
        match = re.fullmatch(r"/api/tasks/([0-9a-fA-F-]{36})(/stop)?", path)
        check(match and method == ("POST" if match[2] else "GET"), "notFound")
        t = get_task(store, db, match[1])
        if not native:
            web_scope.verify(store, db, t)
        if match[2]:
            if native and t.get("answerJob"):
                fields(body, "operationID run")
                check(uid(body["run"]) == t["run"], "conflict")
            else:
                fields(body, "operationID")
            cancel_private(db, t, uid(body["operationID"]))
        return view(t) if native else dict(view(t), projectID=t["webOrigin"]["revision"])
