# SPDX-License-Identifier: MPL-2.0
"""Private host control state. Wire callers never supply an authenticated identity."""

import base64
import contextlib
import hashlib
import json
import os
import re
import sqlite3
import stat
import time
import uuid
from pathlib import Path
from urllib.parse import urlsplit


class Reject(Exception):
    pass


def check(ok, reason="invalidResponse"):
    if not ok:
        raise Reject(reason)


def text(value, size=256):
    check(isinstance(value, str) and value.strip() and "\0" not in value)
    check(len(value.encode()) <= size, "tooLarge")
    return value


_NEW = object()


def uid(value=_NEW):
    if value is _NEW:
        return str(uuid.uuid4()).upper()
    check(isinstance(value, str) and len(value) == 36)
    result = str(uuid.UUID(value)).upper()
    check(result == value.upper())
    return result


def member(value):
    check(isinstance(value, str) and re.fullmatch("[a-f0-9]{64}", value))
    return value


def endpoint(value):
    if isinstance(value, str) and re.fullmatch("[a-z2-7]{52}", value):
        raw = base64.b32decode(value.upper() + "====")
        check(base64.b32encode(raw).decode().lower().rstrip("=") == value)
        return raw.hex()
    return member(value)


def https(url, local=False):
    u = urlsplit(text(url, 512))
    check(u.hostname and u.username is None and u.password is None and not u.query and not u.fragment)
    check(u.scheme == "https" or (local and u.scheme == "http" and u.hostname in ("127.0.0.1", "::1")))
    return url


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"), sort_keys=True, allow_nan=False).encode()


def decode(data):
    def unique(pairs):
        obj = dict(pairs)
        check(len(obj) == len(pairs))
        return obj

    obj = json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=lambda _: check(False))
    check(type(obj) is dict)
    encode(obj)  # reject lone surrogate values and non-finite numbers
    return obj


def digest(data):
    return hashlib.sha256(data).hexdigest()


def now():
    return time.time() - 978307200  # Foundation reference date


def verify_root(path, private=False):
    path = Path(path).absolute()
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid() and path.resolve() == path, "notShared")
    if private:
        check(stat.S_IMODE(info.st_mode) == 0o700, "notShared")
    return info.st_dev, info.st_ino


class Store:
    def __init__(self, root, init=False):
        self.root = Path(root).absolute()
        if init:
            self.root.mkdir(mode=0o700, exist_ok=True)
        self.identity = verify_root(self.root, True)
        self.path = self.root / "devices.sqlite3"
        if init:
            with self.tx() as db:
                for sql in [
                    "CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value BLOB)",
                    "CREATE TABLE IF NOT EXISTS peers(id TEXT PRIMARY KEY,address BLOB,remote INTEGER DEFAULT 0,"
                    "directory INTEGER DEFAULT 0,forward INTEGER DEFAULT 0,epoch TEXT)",
                    "CREATE TABLE IF NOT EXISTS grants(peer TEXT,project TEXT,grantID TEXT UNIQUE,name TEXT,"
                    "root TEXT,dev INTEGER,ino INTEGER,files INTEGER,shell INTEGER,PRIMARY KEY(peer,project))",
                    "CREATE TABLE IF NOT EXISTS tasks(id TEXT PRIMARY KEY,peer TEXT,project TEXT,grantID TEXT,"
                    "run TEXT,phase TEXT,updated REAL,body BLOB)",
                    "CREATE TABLE IF NOT EXISTS receipts(peer TEXT,id TEXT,grantID TEXT,hash TEXT,body BLOB,"
                    "PRIMARY KEY(peer,id))",
                ]:
                    db.execute(sql)
                os.chmod(self.path, 0o600)
        check(self.path.is_file(), "unavailable")

    @contextlib.contextmanager
    def tx(self, *, timeout=3):
        check(verify_root(self.root, True) == self.identity, "notShared")
        if os.path.lexists(self.path):
            st = self.path.lstat()
            check(
                stat.S_ISREG(st.st_mode)
                and st.st_uid == os.geteuid()
                and st.st_nlink == 1
                and stat.S_IMODE(st.st_mode) == 0o600,
                "notShared",
            )
        db = sqlite3.connect(self.path, timeout=timeout, isolation_level=None)
        db.row_factory = sqlite3.Row
        try:
            db.execute("PRAGMA synchronous=FULL")
            db.execute("PRAGMA secure_delete=ON")
            db.execute("BEGIN IMMEDIATE")
            yield db
            db.commit()
        finally:
            db.close()

    @staticmethod
    def config(db):
        values = dict(
            name="Linux", executor=False, center=False, forwarder=False, primary=None, backup=None, relay="off"
        )
        values.update({k: json.loads(v) for k, v in db.execute("SELECT key,value FROM settings")})
        return values

    @staticmethod
    def update(db, **values):
        db.executemany("INSERT OR REPLACE INTO settings VALUES(?,?)", [(k, encode(v)) for k, v in values.items()])

    @staticmethod
    def peer(db, who):
        p = db.execute("SELECT * FROM peers WHERE id=?", (member(who),)).fetchone()
        check(p, "notShared")
        return p

    def revoke(self, db, who, project=None):
        self.peer(db, who)
        if project is not None:
            db.execute("DELETE FROM grants WHERE peer=? AND project=?", (who, project))
            return
        db.execute("DELETE FROM grants WHERE peer=?", (who,))
        db.execute("DELETE FROM peers WHERE id=?", (who,))
        for key in ("primary", "backup"):
            if self.config(db)[key] == who:
                self.update(db, **{key: None})

    def grant(self, db, who, project, name, root, files, shell, *, workbench=False):
        if workbench:
            check(who == "workbench" and not shell)
        else:
            self.peer(db, who)
        root = Path(root).absolute()
        dev, ino = verify_root(root)
        check(root != self.root and root not in self.root.parents and self.root not in root.parents)
        check(not shell or files)
        check("/" not in text(name, 1024) and "\\" not in name)
        project = uid(project)
        check(
            db.execute("SELECT count(*) FROM grants WHERE peer=? AND project<>?", (who, project)).fetchone()[0]
            < 512
        )
        grant = uid()
        if workbench:
            self.forget_drafts(db, project)
        db.execute(
            "INSERT OR REPLACE INTO grants VALUES(?,?,?,?,?,?,?,?,?)",
            (who, project, grant, name, str(root), dev, ino, files, shell),
        )
        return grant

    @staticmethod
    def forget_drafts(db, project):
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='task_schedules'").fetchone():
            db.execute("DELETE FROM task_schedules WHERE grantID IN "
                       "(SELECT grantID FROM grants WHERE peer='workbench' AND project=?)", (project,))
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='desktop_threads'").fetchone():
            db.execute(
                "DELETE FROM desktop_threads WHERE grantID IN "
                "(SELECT grantID FROM grants WHERE peer='workbench' AND project=?)",
                (project,),
            )
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='desktop_drafts'").fetchone():
            db.execute(
                "DELETE FROM desktop_drafts WHERE grantID IN "
                "(SELECT grantID FROM grants WHERE peer='workbench' AND project=?)",
                (project,),
            )

    def access(self, db, peer, project, grant, *, workbench=False):
        from models import current

        check(current(db, workbench)["executor"], "notShared")
        if workbench:
            check(peer == "workbench", "notShared")
        else:
            self.peer(db, peer)
        row = db.execute(
            "SELECT * FROM grants WHERE peer=? AND project=? AND grantID=?", (peer, project, grant)
        ).fetchone()
        check(row, "notShared")
        try:
            check(verify_root(row["root"]) == (row["dev"], row["ino"]), "notShared")
        except OSError:
            raise Reject("notShared")
        return row
