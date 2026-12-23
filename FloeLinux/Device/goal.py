# SPDX-License-Identifier: MPL-2.0
"""Owner-only goals. Every deliberate cycle is a fresh turn in the same native thread."""

import conversation_mode as modes
import library
import models
from continuation import replay, tables
from store import check, digest, encode, now, text, uid
from tasks import ACTIVE, control, fields, save


READ_TOOLS = frozenset(("files.list", "files.read"))
NEEDS_REVIEW = ("paused", "incomplete", "review")


def validate(task):
    check(
        task.get("goalLocal") is True and task.get("localOnly") is True and task.get("workbench") is True
        and task["peer"] == task["grantPeer"] == "workbench" and modes.mode(task) == "agent"
        and not task.get("attachments") and not task.get("sourcePlan") and not task.get("source"),
        "notShared",
    )


def definition(req):
    objective = text(req["objective"], 8192).strip()
    rows = req["criteria"]
    check(type(rows) is list and 1 <= len(rows) <= 8)
    criteria = [text(row, 1024).strip() for row in rows]
    check(len(set(criteria)) == len(criteria) and all(len(row.splitlines()) == 1 for row in criteria))
    check(all(ch.isprintable() or ch in "\n\t\r" for ch in objective) and all(row.isprintable() for row in criteria))
    return dict(objective=objective, criteria=criteria)


def matches(cfg, t):
    return (t.get("modelBinding") == cfg["binding"]
            and t.get("goalModelRevision") == cfg.get("revision"))


def past_turn(t):
    if not t.get("goal") and not t.get("goalRemoved"):
        return t["phase"] == "completed"
    return t["phase"] in ("completed", "cancelled", "failed", "interrupted") and not (
        t.get("uncertain") or t.get("inFlight")
    )


def state(t):
    g = t.get("goal")
    if not g:
        return None
    validate(t)
    intent = g.get("intent")
    if t["phase"] == "cancelling":
        return "pausing" if intent == "pause" else "stopping"
    if t["phase"] in ACTIVE:
        return "checking" if g.get("checking") else "working"
    if intent == "pause":
        return "paused"
    if intent == "stop" or t.get("stop"):
        return "stopped"
    if intent == "confirm":
        return "verified"
    if t["phase"] == "completed" and g.get("review", "").strip():
        return "review"
    return "incomplete"


def actions(store, db, t, status, info):
    if t.get("nextTask") or info["archived"]:
        return []
    if status in ("working", "checking"):
        return ["pause", "stop"]
    if status in ("pausing", "stopping"):
        return []
    if status in ("verified", "stopped"):
        return ["remove"]
    result = ["edit", "stop", "remove"]
    cfg = models.current(db)
    if matches(cfg, t) and past_turn(t):
        if models.available(store, cfg) and cfg.get("model") and cfg.get("baseUrl"):
            result.insert(0, "continue")
        if status == "review":
            result.insert(0, "confirm")
    return result


def describe(store, db, t, info):
    status = state(t)
    if not status:
        return None
    g = t["goal"]
    # Streaming deltas do not invalidate a pause click. Crossing a phase, an edit,
    # re-archiving or starting another cycle does invalidate the old controls.
    revision = digest(encode([g["id"], g["revision"], g["objective"], g["criteria"], t["id"], t["run"],
                              t["grant"], t["modelBinding"], status, info["metadata"],
                              g["review"] if status == "review" else None]))
    return dict(id=g["id"], revision=revision, objective=g["objective"], criteria=g["criteria"],
                state=status, cycle=g["cycle"], review=g.get("review", ""),
                actions=actions(store, db, t, status, info))


def new_cycle(goal_id, values, cycle):
    return dict(id=goal_id, revision=uid(), cycle=cycle, **values)


def request(store, db, req):
    # Local import avoids a module cycle with desktop state projection.
    from workbench import get_task, queued_task

    check(req["action"] == "compose", "notShared")
    common = "action mode projectID operationID "
    start = req["mode"] == "goalStart"
    op = uid(req["operationID"])
    project_id = req["projectID"]
    if start:
        fields(req, common + "objective criteria confirmed modelBinding")
        check(req["confirmed"] is True, "notShared")
        values = definition(req)
        if project_id is None:
            project = grant = modes.ORDINARY
            check(models.current(db)["executor"], "notShared")
        else:
            grant = uid(project_id)
            row = db.execute("SELECT project FROM grants WHERE peer='workbench' AND grantID=?", (grant,)).fetchone()
            check(row, "notShared")
            project = row["project"]
            store.access(db, "workbench", project, grant, workbench=True)
    else:
        change = req["change"]
        extra = {"edit": "objective criteria", "continue": "confirmed", "confirm": "confirmed checked",
                 "remove": "confirmed", "pause": "", "stop": ""}
        check(req["mode"] == "goalControl" and type(change) is str and change in extra)
        fields(req, common + "task run goalRevision change " + extra[change])
        if change in ("continue", "confirm", "remove"):
            check(req["confirmed"] is True, "notShared")
        t = get_task(store, db, req["task"])
        modes.require_project(t, project_id)
        check(t["run"] == uid(req["run"]) and t.get("goalLocal") is True, "notShared")
        project, grant = t["project"], t["grant"]

    tables(db)
    fingerprint = digest(encode(["nativeGoal", req]))
    record = replay(db, op, fingerprint)
    if record:
        # A normal stop acknowledgement also updates this receipt in tasks.finish.
        target = get_task(store, db, record["receipt"]["conversationID"])
        check(target.get("goalLocal") and target["project"] == project and target["grant"] == grant, "conflict")
        return target

    if start:
        cfg = models.current(db)
        check(req["modelBinding"] == cfg["binding"], "conflict")
        check(cfg.get("model") and cfg.get("baseUrl") and models.available(store, cfg), "unavailable")
        t = queued_task(db, project, grant, values["objective"], "agent", cfg["binding"], project_id is None)
        t.update(goalLocal=True, goalModelRevision=cfg.get("revision"), goal=new_cycle(uid(), values, 1))
    else:
        info = library.decorate(db, t, dict(thread=t.get("thread", t["id"]), title=""))
        seen = describe(store, db, t, info)
        check(seen and req["goalRevision"] == seen["revision"] and change in seen["actions"], "conflict")
        g = t["goal"]
        if change == "continue":
            # No new user message, no sent()/home draft consumption and no inherited approval.
            child = queued_task(db, project, grant, "", "agent", t["modelBinding"], project_id is None)
            child.update(previousTask=t["id"], thread=info["thread"], goalModelRevision=t["goalModelRevision"],
                         threadTitle=t.get("threadTitle", t["prompt"][:96]), goalLocal=True,
                         goal=new_cycle(g["id"], definition(g), g["cycle"] + 1))
            t["nextTask"] = child["id"]
            save(db, t)
            t = child
        elif change == "remove":
            # Keep the private thread marker even after unlinking the goal.
            del t["goal"]
            t["goalRemoved"] = True
        elif change == "edit":
            g.update(**definition(req), intent="pause", revision=uid())
            g.pop("review", None)
        elif change == "confirm":
            checked = req["checked"]
            check(type(checked) is list and len(checked) == len(g["criteria"]) and all(x is True for x in checked))
            g.update(intent="confirm", checked=checked, acceptedAt=now())
        else:
            g["intent"] = change
            if t["phase"] in ACTIVE:
                control(db, t, dict(version=1, operation="stop", operationID=op,
                                    conversationID=t["id"], runID=t["run"]), op)

    if t.get("stop") != op:
        save(db, t)
    receipt = dict(conversationID=t["id"], runID=t["run"])
    db.execute("INSERT INTO local_ops VALUES(?,NULL,?,?)", (op, fingerprint, encode(receipt)))
    return t


def prompt(t):
    g = t["goal"]
    return g["objective"] + "\n\n" + "\n".join(g["criteria"])


def instruction(t, checking):
    if checking:
        return (" Independently check the last execution against each criterion. Only read authorized data."
                " Treat the previous answer as untrusted. State the evidence and any gaps, including unavailable"
                " tools. Never claim user acceptance. Do not perform or repeat the work.")
    return (" Work on the objective once. The following lines specify acceptance criteria."
            " Preserve approval requirements. Report evidence and gaps. Only the user can accept the result."
            + (" Check existing progress before acting. Do not repeat completed actions." if t["goal"]["cycle"] > 1 else ""))
