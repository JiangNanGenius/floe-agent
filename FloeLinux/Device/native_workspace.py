# SPDX-License-Identifier: MPL-2.0
"""Private Agent workspaces follow the state root and stay outside project grants."""

import conversation_mode as modes
import models
import task_access
import web_scope
from store import Reject, check, uid, verify_root


def private(store, task, create=False):
    check(modes.is_ordinary(task) and modes.mode(task) == "agent" and task.get("privateFiles") is True
          and not any(k in task for k in ("webOrigin", "sourcePlan", "scheduledTurn", "goal")), "notShared")
    thread = uid(task.get("thread", task["id"]))
    parent = store.root / "PrivateTasks"
    folder = parent / thread
    try:
        if create:
            parent.mkdir(mode=0o700, exist_ok=True)
        verify_root(parent, True)
        if create:
            folder.mkdir(mode=0o700)
        dev, ino = verify_root(folder, True)
    except OSError:
        raise Reject("notShared") from None
    return dict(root=str(folder), files=True, shell=False, dev=dev, ino=ino, peer="workbench",
                grantID=modes.ORDINARY, project=modes.ORDINARY, name="PrivateTasks/" + thread)


def permission(store, grant, enabled):
    check(type(enabled) is bool)
    with store.tx() as db:
        models.idle(db)
        row = db.execute("SELECT * FROM grants WHERE peer='workbench' AND grantID=?", (uid(grant),)).fetchone()
        check(row and bool(row["files"]) != enabled, "conflict")
        if enabled:
            check(verify_root(row["root"]) == (row["dev"], row["ino"]), "notShared")
        else:
            web_scope.change(db, grant, False, False)
            task_access.tables(db)
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_review'").fetchone():
                db.execute("DELETE FROM desktop_review WHERE grantID=?", (grant,))
            db.execute("DELETE FROM desktop_consent WHERE grantID=?", (grant,))
            db.execute("DELETE FROM desktop_pending_consent WHERE grantID=?", (grant,))
        db.execute("UPDATE grants SET files=?,shell=0 WHERE peer='workbench' AND grantID=?", (enabled, grant))
    return True
