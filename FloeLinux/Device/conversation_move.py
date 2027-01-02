# SPDX-License-Identifier: MPL-2.0
"""Transfer only idle local text history. Caller owns one immediate SQLite transaction."""

import conversation_mode as modes
import library
import models
import reasoning
from continuation import replay, tables
from store import Reject, check, decode, digest, encode, uid
from tasks import fields
from workbench import LOCAL, draft_table

# Unknown dependencies must opt in. In particular, never transplant a web origin,
# a plan, a file stamp, an approval, a worker lease or a goal into another grant.
TEXT_FIELDS = frozenset(
    """
    id run project grant peer grantPeer workbench localOnly ordinary taskMode modelBinding
    version phase started updated prompt output activities queue backlog effectLog order
    thread threadTitle previousTask nextTask reasoningEffort
""".split()
)
SOURCE = "action mode projectID task run thread version metadata"


def eligible(t):
    return (
        t.get("phase") == "completed"
        and t.get("localOnly") is True
        and t.get("workbench") is True
        and t.get("peer") == t.get("grantPeer") == LOCAL
        and t.get("effectLog") == 1
        and t.get("taskMode", "agent") in ("agent", "chat")
        and ("reasoningEffort" not in t or (
            t["reasoningEffort"] in reasoning.LEVELS and
            (t["reasoningEffort"] != "fast" or t["taskMode"] == "chat")
        ))
        and t.keys() <= TEXT_FIELDS
        and t.get("queue") == []
        and t.get("backlog", []) == []
        and isinstance(t.get("activities"), list)
        and all(isinstance(a, dict) and a.get("toolName") == "user.question" for a in t["activities"])
    )


def scope(store, db, grant):
    check(models.current(db)["executor"], "notShared")
    if grant is None:
        return (modes.ORDINARY, modes.ORDINARY, None)
    row = db.execute("SELECT project FROM grants WHERE peer=? AND grantID=?", (LOCAL, uid(grant))).fetchone()
    check(row, "notShared")
    current = store.access(db, LOCAL, row["project"], grant, workbench=True)
    return (current["project"], grant, current["name"])


def inspect(db, req, source):
    thread = uid(req["thread"])
    project, grant, _ = source
    # Read the entire persisted chain, including turns outside the recent list.
    # Every turn claiming this thread must occur exactly once in the linked list.
    index = {}
    for row in db.execute(
        "SELECT id,grantID FROM tasks WHERE peer=? AND "
        "(id=? OR json_extract(CAST(body AS TEXT),'$.thread')=?) LIMIT 4097",
        (LOCAL, thread, thread),
    ):
        check(row["grantID"] == grant, "conflict")
        index[row["id"]] = True
    check(len(index) <= 4096, "tooLarge")
    turns, stamps = [], []
    cid, later = uid(req["task"]), None
    while cid:
        check(index.pop(cid, False), "conflict")
        row = db.execute(
            "SELECT * FROM tasks WHERE id=? AND peer=? AND grantID=?", (cid, LOCAL, grant)
        ).fetchone()
        check(row and row["project"] == project, "notShared")
        t = decode(row["body"])
        check(eligible(t), "conflict")
        check(
            t["project"] == project and t["grant"] == grant and modes.project_id(t) == req["projectID"],
            "notShared",
        )
        check(
            t["id"] == cid
            and t["run"] == row["run"]
            and t["phase"] == row["phase"]
            and t["updated"] == row["updated"]
            and t.get("thread", cid) == thread
            and t.get("nextTask") == later,
            "conflict",
        )
        if not turns:
            check(req["run"] == t["run"] and req["version"] == t["version"], "conflict")
            mode = modes.mode(t)
            info = library.decorate(db, t, dict(thread=thread, title=""))
            check(not info["archived"] and req["metadata"] == info["metadata"], "conflict")
        check(modes.mode(t) == mode, "conflict")
        draft = db.execute("SELECT * FROM desktop_drafts WHERE task=?", (cid,)).fetchall()
        check(len(draft) <= 1, "conflict")
        revision = None
        if draft:
            d = draft[0]
            check(d["grantID"] == grant, "conflict")
            text = decode(d["body"])
            fields(text, "content anchor cursor operationID", "taskMode mode files chatChoice")
            if "chatChoice" in text:
                check(mode == "chat" and reasoning.validate_draft(text["chatChoice"])["binding"]
                      == t.get("modelBinding"), "conflict")
            check(text.get("files", []) == [] and text.get("taskMode", mode) == mode, "conflict")
            revision = (d["revision"], digest(d["body"]))
        stamps.append((digest(row["body"]), revision))
        turns.append(cid)
        later, cid = cid, t.get("previousTask")
    check(not index and later == thread, "conflict")
    return turns, digest(encode([source, req["metadata"], stamps]))


def request(store, db, req):
    preview = req["mode"] == "moveOptions"
    fields(req, SOURCE + ("" if preview else " destinationID revision operationID confirmed"))
    check(req["action"] == "compose" and type(req["version"]) is int, "notShared")
    source = scope(store, db, req["projectID"])
    draft_table(db)
    tables(db)
    if not preview:
        check(req["mode"] == "moveThread" and req["confirmed"] is True)
        op = uid(req["operationID"])
        target = scope(store, db, req["destinationID"])
        check(source[1] != target[1], "conflict")
        fingerprint = digest(encode(["moveThread", req]))
        previous = replay(db, op, fingerprint)
        if previous:
            receipt = previous["receipt"]
            check(
                db.execute(
                    "SELECT 1 FROM desktop_threads WHERE grantID=? AND thread=? AND revision=?",
                    (target[1], req["thread"], receipt["metadata"]),
                ).fetchone(),
                "conflict",
            )
            return receipt

    import task_schedule
    task_schedule.change_owner(db, req["thread"], "check" if preview else "move")
    turns, stamp = inspect(db, req, source)
    if preview:
        options = []
        candidates = [None] + [r[0] for r in db.execute("SELECT grantID FROM grants WHERE peer=?", (LOCAL,))]
        for candidate in candidates:
            if candidate == req["projectID"]:
                continue
            try:
                target = scope(store, db, candidate)
            except Reject:
                continue
            options.append(dict(id=candidate, name=target[2], revision=digest(encode([stamp, target]))))
        return dict(targets=options, count=len(turns))

    check(req["revision"] == digest(encode([stamp, target])), "conflict")
    old, new, thread = source[1], target[1], req["thread"]
    check(
        not db.execute("SELECT 1 FROM desktop_threads WHERE thread=? AND grantID<>?", (thread, old)).fetchone(),
        "conflict",
    )
    import task_access
    task_access.forget(db, thread)
    metadata = uid()
    for cid in turns:
        task = decode(db.execute("SELECT body FROM tasks WHERE id=?", (cid,)).fetchone()[0])
        task.update(project=target[0], grant=new, version=task["version"] + 1)
        if new == modes.ORDINARY:
            task["ordinary"] = True
        else:
            task.pop("ordinary", None)
        # Preserve chronology, IDs and run receipts. No dispatch and no save() timestamp bump.
        check(
            db.execute(
                "UPDATE tasks SET project=?,grantID=?,body=? WHERE id=? AND grantID=? AND peer=?",
                (target[0], new, encode(task), cid, old, LOCAL),
            ).rowcount
            == 1,
            "conflict",
        )
        db.execute(
            "UPDATE desktop_drafts SET grantID=?,revision=? WHERE task=? AND grantID=?", (new, uid(), cid, old)
        )
    if not db.execute(
        "UPDATE desktop_threads SET grantID=?,revision=? WHERE grantID=? AND thread=?",
        (new, metadata, old, thread),
    ).rowcount:
        db.execute("INSERT INTO desktop_threads VALUES(?,?,NULL,0,0,?)", (new, thread, metadata))
    check(
        scope(store, db, req["projectID"]) == source and scope(store, db, req["destinationID"]) == target,
        "notShared",
    )
    receipt = dict(task=req["task"], projectID=req["destinationID"], metadata=metadata)
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(receipt)))
    return receipt
