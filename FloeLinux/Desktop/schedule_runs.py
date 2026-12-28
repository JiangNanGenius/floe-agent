# SPDX-License-Identifier: MPL-2.0
"""Inspect native dispatch receipts and saved executor follow-ups."""

from typing import NamedTuple, Optional

import conversation_mode as modes
import desktop_ops
import local_reading
import task_schedule
from store import Reject, Store, check, decode, uid
from tasks import ACTIVE

LIMIT = 12


class Run(NamedTuple):
    due: int
    task: str
    run: str
    phase: str
    version: int
    notice: Optional[str] = None


def _run(due, child):
    phase = child["phase"]
    notice = None
    if phase not in ACTIVE and (child.get("uncertain") or child.get("inFlight")):
        notice = "unknownEffect"
    elif phase in ("failed", "interrupted", "blocked", "cancelled") and child.get("reason") in (
        "serviceRestarted", "stopRequested", "reviewOrPermissionChanged", "serviceStopped",
        "executionFailed", "timeout", "providerFailure", "disconnected", "tooLarge", "permissionRevoked",
    ):
        notice = child["reason"]
    return Run(due, child["id"], child["run"], phase, child["version"], notice)


def _anchor(store, db, key, revision):
    project, task, run, thread, _ = key
    grant = modes.ORDINARY if project is None else uid(project)
    source = task_schedule.owner(store, db, task, run, thread, grant)
    modes.require_project(source, project)
    plan = task_schedule.read(db, thread)
    check(plan and plan["revision"] == revision and plan["grant"] == grant
          and plan["thread"] == thread and type(plan.get("last")) is int, "conflict")
    return source, plan


def _receipt(store, db, plan, op, child):
    # The original follow receipt names its child. Its request hash pins the
    # preceding run. Walk backwards from the schedule's pinned latest run.
    check(decode(op["receipt"]) == {"task": child["id"]}, "conflict")
    previous = uid(child["previousTask"])
    row = db.execute("SELECT run FROM tasks WHERE id=?", (previous,)).fetchone()
    check(row, "notShared")
    parent = task_schedule.owner(store, db, previous, row["run"], plan["thread"], plan["grant"])
    check(parent.get("nextTask") == child["id"] and parent["project"] == child["project"]
          and modes.mode(parent) == modes.mode(child), "notShared")
    request = dict(action="compose", mode="follow", task=previous, run=parent["run"],
                   projectID=modes.project_id(parent), operationID=uid(op["id"]), text=child["prompt"])
    check(desktop_ops.mutation_hash(parent, request) == op["hash"], "conflict")
    return parent


def recent(root, key, revision, selected=None):
    """The current plan only. No fabricated runs for missed or skipped slots."""
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        source, plan = _anchor(store, db, key, revision)
        child = task_schedule.owner(store, db, plan["task"], plan["run"], key[3], plan["grant"])
        check(child["project"] == source["project"] and modes.mode(child) == modes.mode(source), "notShared")
        prefix = "schedule:" + uid(plan["id"]) + ":"
        ops = db.execute(
            "SELECT * FROM local_ops WHERE origin GLOB ? ORDER BY origin DESC LIMIT ?",
            (prefix + "*", LIMIT),
        ).fetchall()
        rows, result = [], None
        for op in ops:
            suffix = op["origin"][len(prefix):]
            due = int(suffix)
            check(str(due) == suffix and due > 0 and (due < rows[-1].due if rows else due == plan["last"]),
                  "conflict")
            parent = _receipt(store, db, plan, op, child)
            item = _run(due, child)
            rows.append(item)
            if selected == item and item.phase not in ACTIVE:
                # Only already-visible text. No raw event, tool or error payloads.
                readable = (item.notice != "unknownEffect" and
                            item.phase in ("completed", "failed", "interrupted", "cancelled"))
                result = local_reading.visible(child["output"]) if readable else ""
            child = parent
        check(rows and (selected is None or result is not None), "conflict")
        if source["id"] != child["id"] and not any(r.task == source["id"] for r in rows):
            # The dialog can stay open across dispatch, or be opened from
            # a newer manual turn. Require an unbroken link in either case.
            def reaches(start, end):
                return any(t["id"] == end for t in
                           local_reading._backward(store, db, key[0], start, lambda: True))

            check(reaches(source["id"], plan["task"]) or reaches(child["id"], source["id"]), "notShared")
        return rows, result


def check_run(store, db, key, revision, item):
    _, plan = _anchor(store, db, key, revision)
    row = task_schedule.owner(store, db, item.task, item.run, key[3], plan["grant"])
    origin = f"schedule:{plan['id']}:{item.due}"
    op = db.execute("SELECT * FROM local_ops WHERE origin=?", (origin,)).fetchone()
    check(op and _run(item.due, row) == item, "conflict")
    _receipt(store, db, plan, op, row)


def unchanged(root, key, revision, item):
    """Short final fence on GTK delivery. Never wait for the normal writer timeout."""
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            check_run(store, db, key, revision, item)
        return True
    except task_schedule.ERRORS:
        return False


class Entry(NamedTuple):
    project: Optional[str]
    thread: str
    task: str
    run: str
    revision: str
    title: str
    state: str
    due: Optional[int]
    last: Optional[int]
    outcome: Optional[str]


def _entry(store, db, thread, grant):
    import library
    import workbench

    plan = task_schedule.read(db, thread)
    check(plan and plan["grant"] == grant and plan["thread"] == thread, "notShared")
    task = task_schedule.owner(store, db, plan["task"], plan["run"], thread, grant)
    project = modes.project_id(task)
    check((project is None and grant == modes.ORDINARY) or project == grant, "notShared")
    brief = workbench.view(task, True)
    brief.update(thread=thread, title=task.get("threadTitle", brief["title"]))
    title = library.decorate(db, task, brief)["title"]
    check(isinstance(title, str) and isinstance(task.get("phase"), str))
    check(plan["state"] in ("active", "paused", "review", "sent", "missed", "cancelled"))
    check(plan["state"] != "active" or plan.get("due") is not None)
    for stamp in (plan.get("due"), plan.get("last")):
        check(stamp is None or (type(stamp) is int and 0 < stamp < 253402214400))
    return Entry(project, thread, task["id"], task["run"], uid(plan["revision"]),
                 local_reading.visible(title)[:96], plan["state"], plan["due"], plan.get("last"),
                 task["phase"] if plan.get("last") else None)


def schedules(root, projects, offset):
    """Read a bounded page of existing schedules, independent of the recent tasks limit."""
    if not projects:
        return (), False
    grants = tuple(modes.ORDINARY if p is None else uid(p) for p in projects)
    marks = ",".join("?" for _ in grants)
    store = Store(root)
    with store.tx(timeout=0.1) as db:
        if not db.execute("SELECT 1 FROM sqlite_master WHERE name='task_schedules'").fetchone():
            return (), False
        rows = db.execute(
            f"SELECT thread,grantID,state,due FROM task_schedules WHERE grantID IN ({marks}) "
            "ORDER BY CASE state WHEN 'active' THEN 0 WHEN 'paused' THEN 1 ELSE 2 END,"
            "due IS NULL,due,thread LIMIT ? OFFSET ?", (*grants, LIMIT + 1, offset)
        ).fetchall()
        result = []
        for row in rows[:LIMIT]:
            try:
                item = _entry(store, db, uid(row["thread"]), row["grantID"])
                check(item.state == row["state"] and item.due == row["due"])
                result.append(item)
            except task_schedule.ERRORS:
                continue  # An archived, revoked or damaged record cannot expose a title.
        return tuple(result), len(rows) > LIMIT


def current_entry(root, item):
    """Bind a click to its original schedule, run and access, never to the row position."""
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            grant = modes.ORDINARY if item.project is None else uid(item.project)
            return _entry(store, db, item.thread, grant) == item
    except task_schedule.ERRORS:
        return False


# Executor-owned Device Link follow-ups are independent of workbench thread schedules.
# This is a view of the existing C1 records, never an additional queue or receipt.
class FollowRow(NamedTuple):
    peer: str
    epoch: str
    project: str
    grant: str
    root: tuple
    directory: tuple
    plan: str
    revision: int
    seq: int
    version: str
    name: str
    folder: str
    kind: str
    state: str
    once: bool
    due: Optional[int]
    outcome: Optional[str]

    def same_plan(self, other):
        # Only for returning focus. Detail reads always compare the full row.
        return (self.peer, self.epoch, self.project, self.grant, self.root, self.directory, self.plan) == (
            other.peer, other.epoch, other.project, other.grant, other.root, other.directory, other.plan
        )


def _follow_owner(w, store):
    from host import LOCAL
    from store import verify_root
    import os
    import stat

    # Fence a changed service or private root. The socket does not establish
    # that the listening process supports or is polling follow-ups.
    owner = w.draft_owner(store)
    identity = (store.root / "identity").lstat()
    node = (store.root / LOCAL).lstat()
    check(verify_root(store.root, True) == store.identity, "notShared")
    check(stat.S_ISREG(identity.st_mode) and stat.S_IMODE(identity.st_mode) == 0o600
          and identity.st_nlink == 1 and identity.st_size == 32
          and owner[-1] == (identity.st_dev, identity.st_ino, identity.st_mtime_ns)
          and identity.st_uid == node.st_uid == os.geteuid() and stat.S_ISSOCK(node.st_mode), "unavailable")
    return owner, node.st_dev, node.st_ino, node.st_ctime_ns


def _follow_ready(store, db):
    # Local desktop/status have no live follow-up capability. These checks
    # authorize reads only. Never probe with follow.local/tables (creates schema).
    db.execute("PRAGMA query_only=ON")
    check(store.config(db)["executor"] is True, "notShared")
    check(db.execute(
        "SELECT count(*) FROM sqlite_master WHERE type='trigger' AND tbl_name='grants' "
        "AND name IN ('follow_revoke','follow_replace')"
    ).fetchone()[0] == 2, "unavailable")
    db.execute("SELECT peer,id,project,grantID,folder,kind,dev,ino,state,due,seq,body,seen FROM follow_plans LIMIT 0")
    db.execute("SELECT id,epoch FROM peers LIMIT 0")
    db.execute("SELECT peer,project,grantID,name,root,dev,ino,files FROM grants LIMIT 0")


def follow_owner(w):
    try:
        store = Store(w.root)
        with store.tx(timeout=0.025) as db:
            _follow_ready(store, db)
            return _follow_owner(w, store)
    except task_schedule.ERRORS:
        return None


def _follow_row(store, db, peer, plan_id):
    import follow
    from store import digest, text
    from tasks import fields

    row = follow.get(db, peer, plan_id)
    epoch = uid(store.peer(db, peer)["epoch"])
    grant = store.access(db, peer, uid(row["project"]), uid(row["grantID"]))
    check(grant["files"] == 1 and follow.scope(db, grant, row["folder"]) == (row["dev"], row["ino"]), "notShared")
    p = task_schedule.record(row["body"])
    fields(p, "planID folder kind state revision checks", "nextAt once")
    check(p["planID"] == row["id"] and p["folder"] == row["folder"] and p["kind"] == row["kind"]
          and p["kind"] in ("quote", "brief") and p["state"] == row["state"]
          and p["state"] in ("active", "paused", "stopped"))
    check(type(row["seq"]) is int and type(p["revision"]) is int and 1 <= p["revision"] <= row["seq"] + 1)
    once = p.get("once", False)
    check(type(once) is bool and not (once and p["state"] == "paused"))
    due = p.get("nextAt")
    check(due == row["due"] and (type(due) is int and 0 < due < 253402214400
                                 if p["state"] == "active" else due is None))
    reports = p["checks"]
    check(type(reports) is list and len(reports) <= 7)
    for report in reports:
        fields(report, "at outcome", "draft")
        check(type(report["at"]) is int and 0 < report["at"] < 253402214400)
        check(report["outcome"] in ("draft", "empty", "unchanged", "failed")
              and ("draft" in report) == (report["outcome"] == "draft"))
        if "draft" in report:
            text(report["draft"], 8192)
    name = local_reading.visible(text(grant["name"], 1024))
    check(name and name.isprintable() and row["folder"].isprintable() and local_reading.visible(row["folder"]))
    item = FollowRow(peer, epoch, row["project"], row["grantID"], (grant["dev"], grant["ino"]),
                     (row["dev"], row["ino"]), row["id"], p["revision"], row["seq"],
                     digest(row["body"]), name, row["folder"], row["kind"], row["state"], once, due,
                     reports[-1]["outcome"] if reports else None)
    return item, reports, row


def follow_page(w, owner, offset):
    # Use the host's follow-list order and cap. No draft payload leaves this worker.
    store = Store(w.root)
    with store.tx(timeout=0.1) as db:
        check(owner == _follow_owner(w, store) and 0 <= offset < 200)
        _follow_ready(store, db)
        rows = db.execute(
            "SELECT peer,id FROM follow_plans ORDER BY (state='stopped'),rowid DESC LIMIT ? OFFSET ?",
            (min(LIMIT + 1, 200 - offset), offset),
        ).fetchall()
        entries = []
        for row in rows[:LIMIT]:
            try:
                entries.append(_follow_row(store, db, row["peer"], row["id"])[0])
            except task_schedule.ERRORS:
                continue
        check(owner == _follow_owner(w, store))
        return tuple(entries), len(rows) > LIMIT


def follow_detail(w, owner, item, action=None):
    """Reject stale control callbacks before accessing the store, even on a current row."""
    check(action is None, "unsupportedVersion")
    store = Store(w.root)
    with store.tx(timeout=0.025) as db:
        check(owner == _follow_owner(w, store), "conflict")
        _follow_ready(store, db)
        current, reports, _ = _follow_row(store, db, item.peer, item.plan)
        check(current == item, "conflict")
        check(owner == _follow_owner(w, store), "conflict")
        return current, tuple((r["at"], r["outcome"], local_reading.visible(r["draft"]) if "draft" in r else None)
                              for r in reversed(reports))


# DeviceTask v2 history is separate from local threads and proactive plans.
class DeviceRow(NamedTuple):
    peer: str
    epoch: str
    project: str
    grant: str
    root: tuple
    task: str
    run: str
    operation: str
    request_hash: str
    name: str
    version: int
    updated: float
    phase: str
    body_hash: str
    deadline: Optional[float]

    def same_task(self, other):
        return (self.peer, self.epoch, self.project, self.grant, self.root, self.task, self.run,
                self.operation, self.request_hash, self.name) == (
            other.peer, other.epoch, other.project, other.grant, other.root, other.task, other.run,
            other.operation, other.request_hash, other.name
        )


def device_owner(w):
    try:
        store = Store(w.root)
        with store.tx(timeout=0.025) as db:
            db.execute("PRAGMA query_only=ON")
            check(store.config(db)["executor"] is True)
            check(db.execute(
                "SELECT p.epoch FROM peers p JOIN grants g ON p.id=g.peer "
                "WHERE p.epoch IS NOT NULL LIMIT 1"
            ).fetchone())
            db.execute("SELECT id,peer,grantID,hash,body FROM receipts LIMIT 0")
            db.execute("SELECT id,peer,project,grantID,run,phase,updated,body FROM tasks LIMIT 0")
            return _follow_owner(w, store)
    except task_schedule.ERRORS:
        return None


def _creation(db, task, operation):
    """Only the host's exact accepted create receipt, never an accepted control."""
    from store import encode, text
    from tasks import fingerprint_request

    op = uid(operation)
    row = db.execute("SELECT hash,body FROM receipts WHERE peer=? AND grantID=? AND id=?",
                     (task["peer"], task["grant"], op)).fetchone()
    receipt = dict(operationID=op, state="accepted", conversationID=task["id"], runID=task["run"])
    check(row and row["body"] == encode(receipt), "notShared")
    original = dict(version=2, operation="create", projectID=task["project"], grantID=task["grant"],
                    operationID=op, text=text(task["prompt"], 65536))
    check(row["hash"] == fingerprint_request(original), "conflict")
    return op, row["hash"]


def _device_row(store, db, peer, cid, operation):
    import task_inspector
    from continuation import access_task
    from store import digest, now, text
    from tasks import detail, load

    epoch = uid(store.peer(db, peer)["epoch"])
    check(uid(cid) == cid, "notShared")
    index = db.execute("SELECT * FROM tasks WHERE id=? AND peer=?", (cid, peer)).fetchone()
    check(index, "notShared")
    t = load(db, cid, peer, uid(index["grantID"]))
    check(not any(k in t for k in ("localOnly", "workbench", "webOrigin", "grantPeer", "source",
                                   "goal", "sourcePlan", "nextTask", "archived")))
    check(all(t[k] == index[k] for k in ("id", "peer", "project", "run", "phase", "updated"))
          and t["grant"] == index["grantID"] and uid(t["project"]) == t["project"]
          and uid(t["run"]) == t["run"] and type(t["version"]) is int and t["version"] > 0)
    grant = access_task(store, db, t)
    name = local_reading.visible(text(grant["name"], 1024))
    check(name and name.isprintable())
    op, fingerprint = _creation(db, t, operation)
    d = detail(t)
    check(d["conversationID"] == cid and d["version"] == t["version"])
    if t["phase"] in ACTIVE:
        check(d["run"]["runID"] == t["run"])
    else:
        end = d["lastTerminal"]
        check(end["confirmed"] is True and end["conversationID"] == cid and end["runID"] == t["run"]
              and end["outcome"] == t["phase"] and t["phase"] in ("completed", "cancelled", "failed",
                                                                  "blocked", "interrupted"))
    phase, _, stamp, counts = task_inspector.summary(t)
    check(stamp)
    deadline = None
    wait = None
    if t["phase"] == "waiting":
        wait = _device_wait(t, now(), grant)
        if wait in ("reviewApproval", "reviewQuestion"):
            deadline = t["expires"]
        else:
            phase = "waiting"
    item = DeviceRow(peer, epoch, t["project"], t["grant"], (grant["dev"], grant["ino"],
                     grant["files"], grant["shell"]), cid, t["run"], op, fingerprint, name,
                     t["version"], t["updated"], phase, digest(index["body"]), deadline)
    return item, t, counts, wait


DEVICE_LIMIT = 200


def device_page(w, owner, offset, focus=None, *, cancel=None):
    # Select candidate operation IDs once. Only the canonical, fingerprint-checked
    # receipts and currently authorized rows count toward either page boundary.
    def still_needed():
        check(cancel is None or not cancel.is_set(), "cancelled")

    still_needed()
    store = Store(w.root)
    with store.tx(timeout=0.1) as db:
        still_needed()
        db.execute("PRAGMA query_only=ON")
        if cancel is not None:
            # Store.tx owns and closes this connection even if SQLite interrupts
            # the receipt aggregation before producing its first row.
            db.set_progress_handler(cancel.is_set, 1000)
        check(owner == _follow_owner(w, store) and 0 <= offset < DEVICE_LIMIT and offset % LIMIT == 0)
        entries = []
        rows = db.execute("""
            WITH receipts_json AS (
                SELECT peer,grantID,id,CASE WHEN json_valid(CAST(body AS TEXT)) THEN CAST(body AS TEXT) END AS j
                FROM receipts
            )
            SELECT t.peer,t.id,min(c.id) AS op FROM receipts_json c
            JOIN tasks t ON t.id=json_extract(c.j,'$.conversationID') AND t.run=json_extract(c.j,'$.runID')
                          AND c.peer=t.peer AND c.grantID=t.grantID
            JOIN peers p ON t.peer=p.id
            JOIN grants g ON t.peer=g.peer AND t.project=g.project AND t.grantID=g.grantID
            WHERE json_extract(c.j,'$.state')='accepted' AND json_type(c.j,'$.response') IS NULL
            GROUP BY t.id HAVING count(*)=1 ORDER BY t.updated DESC,t.id
        """)
        for record in rows:
            still_needed()
            try:
                item = _device_row(store, db, record["peer"], record["id"], record["op"])[0]
            except (ValueError, TypeError, KeyError, IndexError, AttributeError, OverflowError,
                    RecursionError, OSError, Reject):
                continue
            if focus is not None and item.same_task(focus):
                offset = len(entries) // LIMIT * LIMIT if len(entries) < DEVICE_LIMIT else offset
                focus = None
            entries.append(item)
            if len(entries) > DEVICE_LIMIT or (focus is None and len(entries) > offset + LIMIT):
                break
        still_needed()
        check(owner == _follow_owner(w, store))
        if cancel is not None:
            db.set_progress_handler(None, 0)
        # Revocation can shrink the last page. Never return a phantom empty page.
        offset = min(offset, max(0, len(entries) - 1) // LIMIT * LIMIT)
        stop = min(offset + LIMIT, DEVICE_LIMIT)
        return tuple(entries[offset:stop]), len(entries) > stop and stop < DEVICE_LIMIT, offset, (
            stop == DEVICE_LIMIT and len(entries) > DEVICE_LIMIT
        )


def check_device_rows(store, db, rows):
    from store import digest, encode, now
    for r in rows:
        check(uid(store.peer(db, r.peer)["epoch"]) == r.epoch)
        g = store.access(db, r.peer, r.project, r.grant)
        check((g["dev"], g["ino"], g["files"], g["shell"]) == r.root and g["name"] == r.name)
        check(r.deadline is None or now() < r.deadline)
        record = db.execute(
            "SELECT t.body FROM tasks t JOIN receipts c ON c.peer=t.peer AND c.grantID=t.grantID "
            "WHERE t.id=? AND t.peer=? AND t.project=? AND t.grantID=? AND t.run=? AND t.updated=? "
            "AND t.phase=? AND c.id=? AND c.hash=? AND c.body=?",
            (r.task, r.peer, r.project, r.grant, r.run, r.updated,
             "waiting" if r.phase in ("approval", "question") else r.phase, r.operation, r.request_hash,
             encode(dict(operationID=r.operation, state="accepted", conversationID=r.task, runID=r.run)))
        ).fetchone()
        check(record and digest(record["body"]) == r.body_hash)


def device_current(w, owner, rows):
    # Recheck the current grant and exact receipt before drawing a worker's page.
    try:
        store = Store(w.root)
        with store.tx(timeout=0.025) as db:
            db.execute("PRAGMA query_only=ON")
            check(owner == _follow_owner(w, store) and store.config(db)["executor"] is True)
            check_device_rows(store, db, rows)
            return owner == _follow_owner(w, store)
    except task_schedule.ERRORS:
        return False


def device_detail(w, owner, item, *, refresh=False):
    from store import now
    store = Store(w.root)
    with store.tx(timeout=0.025) as db:
        db.execute("PRAGMA query_only=ON")
        check(owner == _follow_owner(w, store))
        row, t, counts, wait = _device_row(store, db, item.peer, item.task, item.operation)
        expired = (row.body_hash == item.body_hash and item.deadline is not None
                   and row.phase == "waiting" and now() >= item.deadline)
        check(row == item or (refresh and row.same_task(item) and (row.version > item.version or expired)),
              "conflict")
        # Never expose a partial answer as a completed result or guess from a raw exception.
        uncertain = bool(t.get("uncertain") or (t.get("inFlight") and t["phase"] != "running"))
        reason = wait
        if row.phase in ("failed", "interrupted", "blocked", "cancelled"):
            if t.get("reason") in (
                "serviceRestarted", "stopRequested", "reviewOrPermissionChanged", "serviceStopped",
                "executionFailed", "timeout", "providerFailure", "disconnected", "tooLarge", "permissionRevoked"
            ):
                reason = t["reason"]
        if uncertain:
            reason = "unknownEffect"
        prompt = local_reading.visible(t["prompt"])
        output = (local_reading.visible(t["output"]) if row.phase == "completed" and not uncertain else None)
        check(owner == _follow_owner(w, store) and (row.deadline is None or now() < row.deadline))
        return row, (counts, reason, prompt[:240], output[:4096] if output else output,
                     bool(output and len(output) > 4096))


def _device_wait(t, at, grant):
    # Only a current v2 request can be reviewed by the paired initiator.
    from store import text
    if "decision" in t or "stop" in t or type(t.get("expires")) not in (int, float):
        return "unconfirmed"
    if not at < t["expires"]:
        return "expired"
    card = t.get("card", {})
    if type(card) is not dict or len(card) != 1:
        return "unconfirmed"
    kind, request = next(iter(card.items()))
    if (type(request) is not dict or request.get("runID") != t["run"]
            or request.get("conversationID") != t["id"]):
        return "unconfirmed"
    if kind == "pendingApproval" and request.get("workspaceID") == t["project"] and request.get("callID"):
        tool = request.get("toolName")
        if (grant["files"] and (tool in ("files.edit", "files.create") or tool == "exec.shell" and grant["shell"])
                and request.get("canAllow") is True and request.get("changesState") is True):
            text(request["callID"])
            return "reviewApproval"
    if kind == "pendingQuestion" and request.get("state") == "awaitingAnswer" and request.get("requestID"):
        questions = request.get("questions")
        if type(questions) is list and len(questions) == 1 and type(questions[0]) is dict:
            q = questions[0]
            if (q.get("answerSensitivity") == "ordinary" and q.get("status") == "pending"
                    and q.get("questionID") and type(q.get("revision")) is int and q["revision"] > 0
                    and q.get("allowsFreeText") is True and q.get("options") == []):
                text(request["requestID"])
                text(q["questionID"])
                return "reviewQuestion"
    return "unconfirmed"
