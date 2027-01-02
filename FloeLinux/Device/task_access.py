# SPDX-License-Identifier: MPL-2.0
"""Local desktop consent. No policy or owner-verification fields in model or browser requests."""
import hashlib
import hmac
import os
import re
import time

import conversation_mode as modes
from files import DENY
from store import check, digest, uid


def tables(db):
    db.execute("CREATE TABLE IF NOT EXISTS desktop_owner_guard (id INTEGER PRIMARY KEY, revision TEXT,"
               "method TEXT,salt BLOB,verifier BLOB,failures INTEGER,until REAL)")
    db.execute("CREATE TABLE IF NOT EXISTS desktop_consent (thread TEXT PRIMARY KEY,grantID TEXT,revision TEXT)")
    db.execute("CREATE TABLE IF NOT EXISTS desktop_pending_consent "
               "(ticket TEXT PRIMARY KEY,grantID TEXT,binding TEXT,expires REAL)")


def guard(db):
    tables(db)
    row = db.execute("SELECT * FROM desktop_owner_guard WHERE id=1").fetchone()
    if not row:
        return dict(method="confirm", revision="")
    check(row["method"] in ("confirm", "password", "fingerprint"), "unavailable")
    return dict(method=row["method"], revision=row["revision"])


def derive(secret, salt):
    check(8 <= len(secret) <= 256 and secret.strip(), "invalidPassword")
    return hashlib.scrypt(secret.encode(), salt=salt, n=2**17, r=8, p=1, maxmem=192*1024**2, dklen=32)


def authorize(store, expected, password, fingerprint, cancelled, *, change=None, new_password=""):
    """Run outside GTK and SQLite locks. Re-check the revision in the committing transaction."""
    with store.tx() as db:
        check(guard(db) == expected, "conflict")
        row = db.execute("SELECT * FROM desktop_owner_guard WHERE id=1").fetchone()
        if row:
            check(row["until"] <= time.time(), "busy")
    method = expected["method"]
    valid = True
    if method == "password":
        valid = len(password) >= 8 and bool(password.strip()) and hmac.compare_digest(
            derive(password, row["salt"]), row["verifier"])
    if "fingerprint" in (method, change) and valid:
        valid = fingerprint(cancelled) is True
    salt = verifier = None
    if valid and change == "password":
        salt = os.urandom(16)
        verifier = derive(new_password, salt)
    with store.tx() as db:
        check(not cancelled.is_set() and guard(db) == expected, "conflict")
        if not valid:
            db.execute("UPDATE desktop_owner_guard SET failures=failures+1,"
                       "until=? + min(60, 1 << min(failures,6)) WHERE id=1", (time.time(),))
            return False
        if change is not None:
            check(change in ("confirm", "password", "fingerprint"))
            db.execute("INSERT OR REPLACE INTO desktop_owner_guard VALUES(1,?,?,?,?,0,0)",
                       (uid(), change, salt, verifier))
            db.execute("DELETE FROM desktop_pending_consent")
        else:
            db.execute("UPDATE desktop_owner_guard SET failures=0,until=0 WHERE id=1")
    return True


def eligible(t, grant):
    return (t.get("localOnly") is True and t.get("workbench") is True
            and t.get("peer") == t.get("grantPeer") == "workbench"
            and not any(k in t for k in ("webOrigin", "ordinary", "source", "goal", "goalLocal",
                                         "sourcePlan", "scheduledTurn"))
            and modes.mode(t) == "agent" and grant["files"] and grant["grantID"] == t["grant"]
            and grant["project"] == t["project"] and grant["peer"] == "workbench")


def revision(db, t, grant):
    if not eligible(t, grant):
        return None
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_consent'").fetchone():
        return None
    row = db.execute("SELECT revision FROM desktop_consent WHERE thread=? AND grantID=?",
                     (t.get("thread", t["id"]), t["grant"])).fetchone()
    return row[0] if row else None


def forget(db, thread):
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_review'").fetchone():
        db.execute("DELETE FROM desktop_review WHERE thread=?", (thread,))
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_consent'").fetchone():
        db.execute("DELETE FROM desktop_consent WHERE thread=?", (thread,))


def set_task(db, t, grant, previous, enable):
    tables(db)
    check(eligible(t, grant) and revision(db, t, grant) == previous, "conflict")
    thread = t.get("thread", t["id"])
    db.execute("DELETE FROM desktop_consent WHERE thread=?", (thread,))
    if enable:
        db.execute("INSERT INTO desktop_consent VALUES(?,?,?)", (thread, t["grant"], uid()))


def draft(db, grant, binding):
    tables(db)
    check(grant["files"] and grant["peer"] == "workbench", "notShared")
    ticket = uid()
    db.execute("DELETE FROM desktop_pending_consent WHERE expires<=?", (time.time(),))
    db.execute("INSERT INTO desktop_pending_consent VALUES(?,?,?,?)",
               (digest(ticket.encode()), grant["grantID"], binding, time.time()+1800))
    return ticket


def discard(db, ticket):
    db.execute("DELETE FROM desktop_pending_consent WHERE ticket=?", (digest(uid(ticket).encode()),))


def consume(db, t, grant, ticket):
    tables(db)
    check(db.execute("DELETE FROM desktop_pending_consent WHERE ticket=? AND grantID=? AND binding=? AND expires>?",
                     (digest(uid(ticket).encode()), t["grant"], t["modelBinding"], time.time())).rowcount, "conflict")
    set_task(db, t, grant, None, True)


def low_risk(command):
    # A closed grammar. Never pass arbitrary input to sh or accept model-supplied risk labels.
    if command in ("pwd", "ls", "ls -l", "ls -lh"):
        return command.split()
    match = re.fullmatch(r"(cat|wc) ([A-Za-z0-9_][A-Za-z0-9_.-]{0,199})", command)
    if match and not DENY.search(match[2]):
        return list(match.groups())
    return None
