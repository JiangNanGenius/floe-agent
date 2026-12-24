# SPDX-License-Identifier: MPL-2.0
"""Read existing native dispatch receipts. Never submit a follow-up or consume a draft."""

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
