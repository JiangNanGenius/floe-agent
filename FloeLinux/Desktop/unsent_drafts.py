# SPDX-License-Identifier: MPL-2.0
"""Explicit New and Recover, local to the GTK home composer."""

import os
import sqlite3
import stat
import time

import conversation_mode as modes
import desktop_ops
import history_attachment
import library
import workbench
from files import parent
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


class ChangedAttachments(Reject):
    def __init__(self, review):
        super().__init__("conflict")
        self.review = review


def checked_files(db, grant, files):
    """Only absence or a different file version can be offered for removal."""
    check(grant and grant["files"], "notShared")
    check(type(files) is list and len(files) <= 4 and all(map(history_attachment.complete, files)))
    check(len({f["path"] for f in files}) == len(files) and sum(f["size"] for f in files) <= 65536)
    valid, changed = [], []
    for index, item in enumerate(files):
        path = item["path"]
        library.excluded(db, grant, path)
        try:
            with parent(grant, path) as (fd, name):
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            changed.append((index, None))
            continue
        check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
              and info.st_dev == grant["dev"], "notShared")
        version = [info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns]
        if version == item["version"]:
            valid.append(item)
        else:
            changed.append((index, version))
    return valid, changed


def exchange(store, scope, current, target, chosen=None, *, default="agent", reviewed=None, text_only=False):
    """Commit before changing the editor. Never consume a task or issue a send."""
    check(current["project"] == scope and "legacy" in current, "notShared")
    uid(current["operationID"])
    with store.tx(timeout=0.025) as db:
        saved = workbench.draft(store, scope, None, db=db)
        check(saved["revision"] == current["revision"] and saved["legacy"] == current["legacy"], "conflict")
        grant = desktop_ops.binding(store, db, scope) if scope is not None else None
        if chosen is not None and grant:
            for item in current["files"]:
                library.excluded(db, grant, item["path"])
        validate(grant, current)
        replacement = dict(content="", cursor=0, anchor=0, files=[], taskMode=default)
        check(not text_only or reviewed is not None)
        check(reviewed is None or chosen is not None)
        if chosen is not None:
            check(target == scope, "notShared")
            check(current["files"] == saved["files"], "conflict")
            stamp(chosen)
            row = db.execute(
                "SELECT revision,body FROM desktop_drafts WHERE grantID=? AND task=?",
                (scope or "", chosen),
            ).fetchone()
            check(row and digest(row["body"]) == row["revision"], "conflict")
            replacement = decode(row["body"])
            check(replacement.pop("scope") == scope and replacement.pop("key") == chosen, "notShared")
            check(set(replacement) - {"chatChoice"} == set(FIELDS))
            check(replacement["content"] or replacement["files"])
            changed = []
            if replacement["files"]:
                replacement["files"], changed = checked_files(db, grant, replacement["files"])
                # Missing parents must never turn a lost root into a recoverable file.
                desktop_ops.binding(store, db, scope)
            validate(grant, replacement)
            if changed or reviewed is not None:
                review = (row["revision"], changed, len(replacement["files"]), bool(replacement["content"]))
                if reviewed is None:
                    raise ChangedAttachments(review)
                check(changed and review == reviewed, "conflict")
                if text_only:
                    check(replacement["content"] and replacement["files"])
                    # Mixed draft: a text copy must not consume its remaining attachments.
                    replacement["files"] = []
                elif not replacement["content"] and not replacement["files"]:
                    # Explicitly removing the last reference leaves the active editor untouched.
                    workbench._remove(db, scope, chosen)
                    return None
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
        if chosen is not None and not text_only:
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
        self.menu = self.owner = self.prompt = None

    def cancel(self):
        if self.prompt:
            self.prompt.close()
            self.prompt = None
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
        if (w.task is None and not w.temp and target and target != w.project
                and (w.page != "task" or w.compact_detail)):
            # The sidebar can start a project while a page or inspector hides
            # the home composer. Keep its draft with its original owner.
            if (not w.state or not w.scope_available(w.state, target) or w.goals.creating
                    or (w.copy_guard and w.copy_guard())):
                return
            if not w.edit or w.edit.get("project") != w.project:
                return
            if w.contents() or w.files:
                if w.scope_available(w.state, w.project):
                    self._exchange(target)
            else:
                w.switch_home_project(target)
            return
        # A return to the same project reuses its hidden composer.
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
        self._exchange(target, chosen)

    def _exchange(self, target, chosen=None, *, reviewed=None, text_only=False):
        w = self.w
        try:
            store = Store(w.root)
            if chosen is not None:
                check(w.draft_source and w.draft_owner(store) == w.draft_source, "notShared")
            row = exchange(store, w.project, w.draft_values(), target, chosen,
                           default=w.preferences["mode"], reviewed=reviewed, text_only=text_only)
        except ChangedAttachments as exc:
            self.review_files(chosen, exc.review)
            return
        except ERRORS:
            self.error()
            return
        if row is None:
            self.sync()
            return
        w.cancel_save()
        w._switch(target, None, False, prepared_home=row)

    def review_files(self, chosen, review):
        w, ui = self.w, self.ui
        before = w.draft_values()
        owner = w.generation, w.project, w.draft_source, before
        _, changed, kept, has_text = review
        dialog, panel = w.modal(ui.tr("Attachments changed", "附件已失效"), width=440, height=310)
        self.prompt = dialog

        def closed(*_):
            if self.prompt is dialog:
                self.prompt = None

        def accept(text_only=False):
            if self.prompt is not dialog or not dialog.get_visible():
                return
            self.prompt = None
            dialog.close()
            if (self.blocked() or not self.home() or not w.input.get_mapped()
                    or owner != (w.generation, w.project, w.draft_source, w.draft_values())):
                return
            self._exchange(w.project, chosen, reviewed=review, text_only=text_only)

        dialog.connect("unrealize", closed)
        if kept:
            message = ui.tr(
                f"Changed or missing attachments: {len(changed)}. Attachments you can keep: {kept}.",
                f"有 {len(changed)} 个附件已更改或缺失。恢复时可保留其余 {kept} 个有效附件。")
            action = ui.tr("Recover with valid attachments", "移除失效附件并恢复")
        elif has_text:
            message = ui.tr("All attachments changed or are missing. Recover the text without them?",
                            "附件均已更改或缺失，是否移除这些附件并取回文字？")
            action = ui.tr("Recover text only", "仅取回文字")
        else:
            message = ui.tr("This draft contains only unavailable attachments. Remove the draft? Files won't be deleted.",
                            "此草稿只有失效的附件。要移除此草稿吗？不会删除文件。")
            action = ui.tr("Remove this draft", "移除此草稿")
        if kept and has_text:
            message += ui.tr(" A text-only copy keeps the original draft.", "仅取回文字副本会保留原草稿。")
        if (kept or has_text) and (before["content"] or before["files"]):
            message += ui.tr(" Your current draft will be saved.", "当前输入会保存到未发送草稿。")
        panel.append(ui.label(message, wrap=True))
        cancel = ui.button(ui.tr("Cancel", "取消"), dialog.close)
        panel.append(cancel)
        panel.append(ui.button(action, accept, style=None if kept or has_text else "destructive-action"))
        if kept and has_text:
            panel.append(ui.button(ui.tr("Recover a text-only copy", "仅取回文字副本"), lambda: accept(True)))
        cancel.grab_focus()

    def open(self, offset=0):
        w, ui = self.w, self.ui
        if self.menu or self.blocked() or not self.home() or not self.owner or not w.input.get_mapped():
            return
        # Opening recovery supersedes a pending return even if the menu is dismissed.
        w.running.cancel()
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
