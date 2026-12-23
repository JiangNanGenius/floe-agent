# SPDX-License-Identifier: MPL-2.0
"""Owner-only browser grants. A browser never receives a desktop grant ID."""

from collections import Counter
from unicodedata import normalize

from store import Reject, check, decode, uid, verify_root
from tasks import fields

LOCAL = "workbench"


def table(db):
    # No provenance in prior databases: never infer sharing from a local grant.
    db.execute(
        "CREATE TABLE IF NOT EXISTS web_projects("
        "grantID TEXT PRIMARY KEY, revision TEXT NOT NULL UNIQUE, shared INTEGER NOT NULL, files INTEGER NOT NULL)"
    )


def change(db, grant, shared, files, expected=None):
    """Compare-and-set for settings. Only the local CLI may omit the expected revision."""
    check(type(shared) is bool and type(files) is bool and (shared or not files))
    table(db)
    row = db.execute("SELECT * FROM grants WHERE peer=? AND grantID=?", (LOCAL, uid(grant))).fetchone()
    check(row and (not files or row["files"]), "notShared")
    # A disabled executor can still be configured locally. Actual use
    # always requires Store.access, including the current executor check.
    if shared:
        try:
            check(verify_root(row["root"]) == (row["dev"], row["ino"]), "notShared")
        except OSError:
            raise Reject("notShared") from None
    old = db.execute("SELECT * FROM web_projects WHERE grantID=?", (grant,)).fetchone()
    check(expected is None or expected == (old["revision"] if old else ""), "conflict")
    if old and old["shared"] == shared and old["files"] == files:
        return
    # Preserve the off revision so a stale enable cannot undo a revocation.
    db.execute("DELETE FROM web_projects WHERE NOT EXISTS "
               "(SELECT 1 FROM grants WHERE grants.grantID=web_projects.grantID AND peer=?)", (LOCAL,))
    db.execute("INSERT INTO web_projects VALUES(?,?,?,?) ON CONFLICT(grantID) DO UPDATE SET "
               "revision=excluded.revision,shared=excluded.shared,files=excluded.files", (grant, uid(), shared, files))


def request(store, req):
    with store.tx() as db:
        if req["mode"] == "set":
            fields(req, "action mode projectID revision shared files")
            check(isinstance(req["revision"], str))
            change(db, uid(req["projectID"]), req["shared"], req["files"], req["revision"])
        else:
            fields(req, "action mode")
            check(req["mode"] == "list")
        table(db)
        visible = available(store, db)
        projects = []
        for r in db.execute(
            "SELECT g.*,w.shared,w.revision,w.files AS webFiles FROM grants g "
            "LEFT JOIN web_projects w USING(grantID) WHERE peer=? ORDER BY name,grantID", (LOCAL,)
        ):
            label = visible[r["grantID"]]["name"] if r["grantID"] in visible else r["name"]
            projects.append(dict(id=r["grantID"], name=r["name"], webName=label, files=bool(r["files"]),
                                 shared=bool(r["shared"]), webFiles=bool(r["webFiles"] and r["files"]),
                                 revision=r["revision"] or ""))
        return dict(projects=projects)


def resolve(store, db, revision):
    table(db)
    row = db.execute(
        "SELECT g.project,g.grantID,w.files FROM web_projects w JOIN grants g USING(grantID) "
        "WHERE w.revision=? AND w.shared=1 AND g.peer=?", (uid(revision), LOCAL)
    ).fetchone()
    check(row, "notShared")
    grant = store.access(db, LOCAL, row["project"], row["grantID"], workbench=True)
    check(not row["files"] or grant["files"], "notShared")
    return dict(grant, files=bool(row["files"]), shell=False)


def origin(t, revision):
    return dict(task=t["id"], run=t["run"], grant=t["grant"], revision=revision)


def original(t, revision):
    return (revision and t.get("webOrigin") == origin(t, revision)
            and t.get("workbench") is True and t.get("localOnly") is True
            and t.get("peer") == t.get("grantPeer") == LOCAL and "previousTask" not in t
            and not any(k in t for k in ("goal", "goalLocal", "sourcePlan", "ordinary", "source"))
            and t.get("taskMode") == "agent")


def verify(store, db, t):
    marker = t.get("webOrigin")
    check(isinstance(marker, dict) and original(t, marker.get("revision")), "notShared")
    grant = resolve(store, db, marker["revision"])
    check(grant["grantID"] == t["grant"] and grant["project"] == t["project"], "notShared")
    return grant


def name_key(name):
    return normalize("NFC", " ".join(name.split())).casefold()


def available(store, db):
    # Only count visible projects. Put the number first so a narrow sidebar
    # cannot conceal the difference. Never use a path or grant as a label.
    visible = {}
    for row in db.execute(
        "SELECT g.*,w.revision,w.files AS webFiles FROM web_projects w JOIN grants g USING(grantID) "
        "WHERE w.shared=1 AND g.peer=? ORDER BY name,grantID", (LOCAL,)
    ):
        try:
            store.access(db, LOCAL, row["project"], row["grantID"], workbench=True)
        except Reject:
            continue
        if row["webFiles"] and not row["files"]:
            continue
        visible[row["grantID"]] = dict(id=row["revision"], name=row["name"])
    counts = Counter(name_key(item["name"]) for item in visible.values())
    used = set(counts)
    serial = Counter()
    for item in visible.values():
        key = name_key(item["name"])
        if counts[key] > 1:
            while True:
                serial[key] += 1
                label = f'{serial[key]} · {item["name"]}'
                if name_key(label) not in used:
                    used.add(name_key(label))
                    item["name"] = label
                    break
    return visible


def listing(store, db, result, view):
    table(db)
    visible = available(store, db)
    result["projects"] = list(visible.values())
    if not visible:
        result["notice"] = "Share a project on the host / 请在本机共享项目"
        return result
    # Require a positive web origin before LIMIT. Native continuations get new task/run IDs.
    for row in db.execute(
        "SELECT t.body FROM tasks t JOIN web_projects w USING(grantID) "
        "JOIN grants g USING(peer,project,grantID) WHERE t.peer=? AND w.shared=1 "
        "AND json_extract(CAST(t.body AS TEXT),'$.webOrigin.revision')=w.revision "
        "ORDER BY t.updated DESC LIMIT 100", (LOCAL,)
    ):
        task = decode(row[0])
        project = visible.get(task["grant"])
        if project and original(task, project["id"]):
            result["tasks"].append(dict(view(task, True), projectID=project["id"]))
    return result
