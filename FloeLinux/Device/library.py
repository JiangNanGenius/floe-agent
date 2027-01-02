# SPDX-License-Identifier: MPL-2.0
"""Owner socket only. Keep display metadata out of prompts, receipts and browser state."""

from pathlib import Path

import conversation_mode as modes
from continuation import access_task
from files import read_file
from store import check, decode, digest, text, uid
from tasks import load


def excluded(db, grant, folder):
    root = Path(grant["root"])
    target = root / folder
    children = set()
    for row in db.execute("SELECT root FROM grants WHERE project<>?", (grant["project"],)):
        other = Path(row[0])
        if root in other.parents:
            check(other != target and other not in target.parents, "notShared")
            if other.parent == target:
                children.add(other.name)
    return children


def preview(db, grant, path):
    path = text(path, 1024)
    excluded(db, grant, path)
    raw, stamp = read_file(grant, path, 128 * 1024, versioned=True)
    content = raw.decode("utf-8-sig")
    check(not any(ord(c) < 32 and c not in "\t\n\r" for c in content), "notShared")
    attachment = (
        dict(path=path, size=len(raw), sha256=digest(raw), version=stamp) if 0 < len(raw) <= 32768 else None
    )
    return dict(content=content, attachment=attachment)


def thread_table(db):
    db.execute(
        "CREATE TABLE IF NOT EXISTS desktop_threads("
        "grantID TEXT, thread TEXT, name TEXT, pinned INTEGER, archived INTEGER, "
        "revision TEXT, PRIMARY KEY(grantID,thread))"
    )


def decorate(db, t, out):
    thread_table(db)
    row = db.execute(
        "SELECT * FROM desktop_threads WHERE grantID=? AND thread=?", (t["grant"], out["thread"])
    ).fetchone()
    out.update(
        pinned=bool(row and row["pinned"]),
        archived=bool(row and row["archived"]),
        metadata=row and row["revision"],
        title=(row and row["name"]) or out["title"],
        canRemove=removable(t) and not t.get("nextTask"),
    )
    if out["archived"]:
        out["follow"] = False
    return out


def removable(t):
    return t["phase"] in ("completed", "failed", "cancelled") and not any(
        t.get(k) for k in ("backlog", "queue", "uncertain", "card")
    )


def erase(db, t, thread):
    """Remove this chain only. Retain operation IDs so a lost response cannot replay work."""
    import task_schedule
    import task_access
    task_schedule.change_owner(db, thread, "delete")
    task_access.forget(db, thread)
    has_drafts = db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_drafts'").fetchone()
    project, grant = t["project"], t["grant"]
    while True:
        check(
            t.get("localOnly")
            and t.get("workbench")
            and t["project"] == project
            and t.get("thread", t["id"]) == thread
            and removable(t),
            "conflict",
        )
        key = (grant, t["id"])
        check(db.execute("DELETE FROM tasks WHERE peer='workbench' AND grantID=? AND id=?", key).rowcount)
        if has_drafts:
            db.execute("DELETE FROM desktop_drafts WHERE grantID=? AND task=?", key)
        if not t.get("previousTask"):
            check(t["id"] == thread)
            break
        prior = load(db, uid(t["previousTask"]), "workbench", grant, local=True)
        check(prior.get("nextTask") == t["id"])
        t = prior
    db.execute("DELETE FROM desktop_threads WHERE grantID=? AND thread=?", (grant, thread))


def name(value):
    value = text(value, 256).strip()
    check(value.isprintable())
    return value


def rename_project(db, grant, req):
    value = name(req["name"])
    check("/" not in value and "\\" not in value)
    check(
        db.execute(
            "UPDATE grants SET name=? WHERE grantID=? AND peer='workbench' AND name=?",
            (value, grant["grantID"], req["previous"]),
        ).rowcount,
        "conflict",
    )
    return dict(ok=True)


def organize(db, t, req, *, bulk=False):
    thread = t.get("thread", t["id"])
    check(req["projectID"] == modes.project_id(t) and req["run"] == t["run"] and req["thread"] == thread, "notShared")
    check(not t.get("nextTask"), "conflict")
    current = decorate(db, t, dict(thread=thread, title=""))
    check(req["metadata"] == current["metadata"], "conflict")
    action = req["change"]
    title, pinned, archived = current["title"], current["pinned"], current["archived"]
    if action == "rename":
        title = name(req["name"])
    elif action in ("pin", "unpin"):
        pinned = action == "pin"
    elif action in ("archive", "restore"):
        if bulk:
            check(current["canRemove"] and archived == (action == "restore"), "conflict")
        else:
            check(current["canRemove"] or action == "restore", "conflict")
        if action == "archive":
            import task_schedule
            task_schedule.change_owner(db, thread, "archive")
        archived = action == "archive"
    else:
        check(action == "delete" and req.get("confirmed") is True and current["canRemove"], "conflict")
        erase(db, t, thread)
        return dict(ok=True)
    db.execute(
        "INSERT OR REPLACE INTO desktop_threads VALUES(?,?,?,?,?,?)",
        (t["grant"], thread, title, pinned, archived, uid()),
    )
    return dict(ok=True)


def search(store, db, req):
    """Bound each transaction. A result always points to the actual matching turn."""
    pattern = req.get("query", "")
    check(isinstance(pattern, str) and len(pattern) <= 256)
    pattern = pattern.strip().casefold()
    offset = req.get("offset", 0)
    check(type(offset) is int and 0 <= offset <= 2**31)
    project = uid(req["projectID"]) if req.get("projectID") else None
    thread = uid(req["thread"]) if req.get("thread") else None
    rows = db.execute(
        "SELECT tasks.body FROM tasks LEFT JOIN grants USING(peer,project,grantID) "
        "WHERE (grants.grantID IS NOT NULL OR (project=? AND grantID=?)) "
        "AND peer='workbench' AND (? IS NULL OR grantID=?) "
        "ORDER BY updated DESC,id LIMIT 33 OFFSET ?",
        (modes.ORDINARY, modes.ORDINARY, project, project, offset),
    )
    hits = []
    for i, row in enumerate(rows):
        if i == 32:
            return dict(hits=hits, offset=offset + i)
        t = decode(row[0])
        key = t.get("thread", t["id"])
        if not t.get("workbench") or not t.get("localOnly") or (thread and key != thread):
            continue
        access_task(store, db, t)
        hit = decorate(db, t, dict(thread=key, title=t.get("threadTitle") or t["prompt"][:96]))
        for source in (t["prompt"], t["output"], hit["title"]):
            pos = source.casefold().find(pattern)
            if pos >= 0:
                hits.append(
                    dict(
                        id=t["id"],
                        projectID=modes.project_id(t),
                        title=hit["title"],
                        archived=hit["archived"],
                        excerpt=source[max(0, pos - 36) : pos + 100],
                    )
                )
                break
    return dict(hits=hits, offset=None)
