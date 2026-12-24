# SPDX-License-Identifier: MPL-2.0
"""Explicit New and Recover, local to the GTK home composer."""

import sqlite3
import time

import conversation_mode as modes
import desktop_ops
import workbench
from store import Reject, Store, check, decode, digest, encode, uid

# A reserved key in desktop_drafts shares the grant's revocation lifecycle.
# Neither a task UUID, the legacy empty slot, nor @files can alias this prefix.
PREFIX = "@unsent:"
PAGE = 8
FIELDS = ("content", "anchor", "cursor", "taskMode", "files")
ERRORS = (
    OSError,
    sqlite3.Error,
    Reject,
    KeyError,
    TypeError,
    ValueError,
    AttributeError,
    OverflowError,
    RecursionError,
)


def stamp(key):
    check(type(key) is str and key.count(":") == 2)
    prefix, nanos, token = key.split(":")
    check(prefix + ":" == PREFIX and len(nanos) == 19 and nanos.isascii() and nanos.isdigit())
    check(uid(token) == token)
    return int(nanos)


def entries(db, scope, offset, limit):
    return [
        row[0]
        for row in db.execute(
            "SELECT task FROM desktop_drafts WHERE grantID=? AND task>=? AND task<? "
            "ORDER BY task DESC LIMIT ? OFFSET ?",
            (scope or "", PREFIX, "@unsent;", limit, offset),
        )
    ]


def dates(root, scope, offset=0, limit=PAGE + 1):
    store = Store(root)
    with store.tx(timeout=0.025) as db:
        if scope is not None:
            desktop_ops.binding(store, db, scope)
        return entries(db, scope, offset, limit)


def validate(grant, row):
    content = row["content"]
    check(type(content) is str and "\x00" not in content and len(content.encode()) <= 1048576)
    for key in ("cursor", "anchor"):
        check(type(row[key]) is int and 0 <= row[key] <= len(content))
    modes.validate(row["taskMode"])
    if "chatChoice" in row:
        check(row["taskMode"] == "chat")
        workbench.reasoning.validate_draft(row["chatChoice"])
    check(type(row["files"]) is list)
    if row["files"]:
        check(grant is not None and grant["files"], "notShared")
        desktop_ops.verify_attachments(grant, row["files"])


def exchange(store, scope, current, target, chosen=None, *, default="agent"):
    """Commit before changing the editor. Never consume a task or issue a send."""
    check(current["project"] == scope and "legacy" in current, "notShared")
    uid(current["operationID"])
    with store.tx(timeout=0.025) as db:
        saved = workbench.draft(store, scope, None, db=db)
        check(saved["revision"] == current["revision"] and saved["legacy"] == current["legacy"], "conflict")
        grant = desktop_ops.binding(store, db, scope) if scope is not None else None
        validate(grant, current)
        replacement = dict(content="", cursor=0, anchor=0, files=[], taskMode=default)
        if chosen is not None:
            check(target == scope, "notShared")
            stamp(chosen)
            row = db.execute(
                "SELECT revision,body FROM desktop_drafts WHERE grantID=? AND task=?",
                (scope or "", chosen),
            ).fetchone()
            check(row and digest(row["body"]) == row["revision"], "conflict")
            replacement = decode(row["body"])
            check(replacement.pop("scope") == scope and replacement.pop("key") == chosen, "notShared")
            check(set(replacement) - {"chatChoice"} == set(FIELDS))
            validate(grant, replacement)
            check(replacement["content"] or replacement["files"])
        if current["content"] or current["files"]:
            latest = entries(db, scope, 0, 1)
            created = max(time.time_ns(), stamp(latest[0]) + 1 if latest else 0)
            key = f"{PREFIX}{created:019d}:{uid()}"
            stamp(key)
            data = {k: current[k] for k in FIELDS}
            if "chatChoice" in current:
                data["chatChoice"] = current["chatChoice"]
            body = encode(dict(scope=scope, key=key, **data))
            db.execute("INSERT INTO desktop_drafts VALUES(?,?,?,?)", (scope or "", key, digest(body), body))
        else:
            check(chosen is not None, "conflict")
        if chosen is not None:
            workbench._remove(db, scope or "", chosen)
        change = dict(replacement, project=scope, revision=saved["revision"], operationID=uid())
        result = workbench.draft(store, scope, None, change, db=db)
        if target != scope:
            result = workbench.draft(store, target, None, db=db)
            validate(desktop_ops.binding(store, db, target) if target is not None else None, result)
        return result


def captions(keys, offset):
    for index, key in enumerate(keys, offset + 1):
        local = time.localtime(stamp(key) // 1_000_000_000)
        yield f"{index}  ·  " + time.strftime("%Y-%m-%d  %H:%M:%S", local)


class Recovery:
    def __init__(self, window, ui):
        self.w, self.ui = window, ui
        title = ui.tr("Recover Unsent Draft", "恢复未发送草稿")
        self.button = ui.button(title, self.open, "document-open-recent", only=True)
        self.button.set_visible(False)
        self.menu = self.owner = None

    def cancel(self):
        if self.menu:
            self.menu.popdown()
        self.menu = None

    def home(self):
        w = self.w
        return bool(
            w.page == "task"
            and w.task is None
            and not w.temp
            and not w.compact_detail
            and not w.goals.creating
            and w.state
            and w.edit
            and w.scope_available(w.state, w.project)
            and w.edit.get("project") == w.project
        )

    def blocked(self):
        w = self.w
        return (
            w.closed
            or w.busy
            or w.composing
            or any(
                d.get_visible() and d.get_modal() and d.get_transient_for() == w.win
                for d in self.ui.gtk.Window.list_toplevels()
            )
        )

    def sync(self):
        w = self.w
        owner = None
        if self.home():
            try:
                latest = dates(w.root, w.project, limit=1)
                if latest:
                    owner = (w.generation, w.project, latest[0])
            except ERRORS:
                pass
        if owner != self.owner:
            self.cancel()
            self.owner = owner
        self.button.set_visible(bool(owner))

    def new(self, target=None):
        w = self.w
        if self.blocked() or self.menu:
            return
        if w.page == "task" and w.task is None and not w.temp:
            if not w.state or (
                not w.edit and (w.scope_available(w.state, w.project) or w.contents() or w.files)
            ):
                return
            if self.home() and w.input.get_mapped() and (w.contents() or w.files):
                if target is None and not w.scope_available(w.state, None):
                    # Older services lack personal tasks. Preserve the shared
                    # home and the project's attachment slot as before.
                    w.select(None)
                    return
                self.commit(target)
                return
        # Selecting a destination from history, another page or temporary
        # chat keeps the existing home text. Do not park an invisible editor.
        w.select(target)

    def error(self):
        self.w.banner.set_text(
            self.ui.tr(
                "Draft unchanged. Check the project, attachments and other windows.",
                "草稿未更改，请检查项目、附件和其他窗口。",
            )
        )

    def commit(self, target, chosen=None):
        w = self.w
        if (
            self.blocked()
            or not self.home()
            or not w.input.get_mapped()
            or not w.scope_available(w.state, target)
        ):
            return
        try:
            row = exchange(
                Store(w.root), w.project, w.draft_values(), target, chosen, default=w.preferences["mode"]
            )
        except ERRORS:
            self.error()
            return
        w.cancel_save()
        w._switch(target, None, False, prepared_home=row)

    def open(self, offset=0):
        w, ui = self.w, self.ui
        if self.menu or self.blocked() or not self.home() or not self.owner or not w.input.get_mapped():
            return
        # Settle a pending autosave before binding menu actions to this revision.
        if not w.flush(timeout=0.025):
            return
        try:
            keys = dates(w.root, w.project, offset)
            labels = list(captions(keys[:PAGE], offset))
        except ERRORS:
            self.error()
            return
        if not keys:
            self.sync()
            return
        generation, scope, before = w.generation, w.project, w.draft_values()
        menu = self.menu = ui.gtk.Popover()
        menu.set_parent(self.button)
        if not menu.get_display().is_composited():
            menu.set_has_arrow(False)
            menu.add_css_class("running-flat")
        panel = ui.box(True, 3)

        def closed(*_):
            if self.menu is menu:
                self.menu = None
            menu.unparent()

        def choose(key=None, page=0):
            if self.menu is not menu or not menu.get_visible():
                return
            self.cancel()
            if (
                not self.home()
                or self.blocked()
                or (w.generation, w.project) != (generation, scope)
                or w.draft_values() != before
            ):
                return
            if key:
                self.commit(scope, key)
            else:
                self.open(page)

        if offset:
            panel.append(
                ui.button(ui.tr("Newer drafts", "较新的草稿"), lambda: choose(page=offset - PAGE), "go-up")
            )
        for key, title in zip(keys, labels):
            panel.append(ui.button(title, lambda k=key: choose(k)))
        if len(keys) > PAGE:
            panel.append(
                ui.button(ui.tr("Older drafts", "更早的草稿"), lambda: choose(page=offset + PAGE), "go-down")
            )
        menu.set_child(panel)
        menu.connect("closed", closed)
        menu.popup()
