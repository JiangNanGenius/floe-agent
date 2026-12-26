# SPDX-License-Identifier: MPL-2.0
"""Inspect native dispatch receipts and saved executor follow-ups."""

from typing import NamedTuple, Optional

import conversation_mode as modes
import desktop_ops
import local_reading
import task_schedule
from store import Store, check, decode, uid
from tasks import ACTIVE

LIMIT = 12


class Run(NamedTuple):
    due: int
    task: str
    run: str
    phase: str
    version: int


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
            item = Run(due, child["id"], child["run"], child["phase"], child["version"])
            rows.append(item)
            if selected == item and item.phase not in ACTIVE:
                # Only already-visible text. No raw event, tool or error payloads.
                result = local_reading.visible(child["output"])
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


def unchanged(root, key, revision, item):
    """Short final fence on GTK delivery. Never wait for the normal writer timeout."""
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            _, plan = _anchor(store, db, key, revision)
            row = task_schedule.owner(store, db, item.task, item.run, key[3], plan["grant"])
            origin = f"schedule:{plan['id']}:{item.due}"
            op = db.execute("SELECT * FROM local_ops WHERE origin=?", (origin,)).fetchone()
            check(op and row["version"] == item.version and row["phase"] == item.phase, "conflict")
            _receipt(store, db, plan, op, row)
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
