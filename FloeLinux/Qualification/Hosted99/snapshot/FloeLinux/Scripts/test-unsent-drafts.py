#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Home composer recovery with a real, isolated SQLite store."""

from pathlib import Path
import runpy
import sqlite3
import time
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
import unsent_drafts as drafts
import desktop_ops
import workbench as wb
from store import Store, Reject, uid


class Drafts(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        (self.other / "read.txt").write_text("separate")
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=1 WHERE grantID=?", (self.second,))
            self.first_file = desktop_ops.read_attachment(
                desktop_ops.binding(self.store, db, self.grant), "read.txt"
            )[0]
            self.second_file = desktop_ops.read_attachment(
                desktop_ops.binding(self.store, db, self.second), "read.txt"
            )[0]

    def get(self, scope=None):
        return wb.draft(self.store, scope, None)

    def keys(self, scope=None, offset=0):
        return drafts.dates(self.store.root, scope, offset)

    def test_swap_selection_and_operation(self):
        first = dict(self.home, content="头🧊\n尾", taskMode="plan", cursor=1, anchor=4)
        blank = drafts.exchange(self.store, None, first, None, default="chat")
        self.assertEqual((blank["content"], blank["taskMode"]), ("", "chat"))
        (key,) = self.keys()
        self.store = Store(self.store.root)
        second = dict(self.get(), content="Second", cursor=3)
        recovered = drafts.exchange(self.store, None, second, None, key)
        for field in drafts.FIELDS:
            self.assertEqual(recovered[field], first[field])
        self.assertNotEqual(recovered["operationID"], first["operationID"])
        self.assertEqual(self.get(), recovered)
        self.assertNotIn(key, self.keys())
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, recovered, None, key)
        again = drafts.exchange(self.store, None, recovered, None, self.keys()[0])
        self.assertEqual(again["content"], "Second")
        self.assertEqual(len(self.keys()), 1)

    def test_same_second_and_pages(self):
        with patch.object(drafts.time, "time_ns", return_value=1800000000000000000):
            for i in range(12):
                drafts.exchange(self.store, None, dict(self.get(), content=f"private {i}"), None)
        keys = self.keys()[: drafts.PAGE] + self.keys(offset=drafts.PAGE)
        self.assertEqual(len(set(keys)), 12)
        labels = list(drafts.captions(keys, 0))
        self.assertEqual(len(set(labels)), 12)
        self.assertNotIn("private", str(labels))
        self.assertEqual(len({s.split("·")[1] for s in labels}), 1)
        for i, k in enumerate(keys):
            self.assertEqual(
                drafts.exchange(self.store, None, self.get(), None, k)["content"], f"private {11 - i}"
            )

    def test_scopes_legacy_and_files(self):
        a, b = self.grant, self.second
        with self.store.tx() as db:
            wb._put(db, a, "", dict(content="legacy", cursor=0, anchor=0, files=[]))
        wb.draft(self.store, b, None, dict(self.get(b), files=[self.second_file]))
        src = dict(self.get(a), files=[self.first_file], taskMode="chat")
        target = drafts.exchange(self.store, a, src, b)
        self.assertEqual(target["files"], [self.second_file])
        self.assertFalse(target["content"])
        self.assertEqual(self.keys(b) + self.keys(), [])
        (key,) = self.keys(a)
        for scope in (None, b):
            with self.assertRaises(Reject):
                drafts.exchange(self.store, scope, self.get(scope), scope, key)
        self.assertEqual(self.get(a)["files"], [])
        result = drafts.exchange(self.store, a, self.get(a), a, key)
        self.assertEqual(result["legacy"], src["legacy"])
        self.assertEqual(result["files"], [self.first_file])
        self.assertEqual(result["taskMode"], "chat")
        self.assertEqual(self.get(b)["files"], [self.second_file])
        self.assertEqual(self.get()["content"], src["content"])
        self.assertEqual(self.keys(a), [])

    def test_files_only_changed_and_replaced(self):
        a = self.grant
        src = dict(self.get(a), content="", anchor=0, cursor=0, files=[self.first_file])
        blank = drafts.exchange(self.store, a, src, a)
        (key,) = self.keys(a)
        path = self.root / "read.txt"
        path.rename(self.root / "original.txt")
        path.write_text("local text")
        for _ in range(2):
            with self.assertRaises((Reject, OSError)):
                drafts.exchange(self.store, a, blank, a, key)
            self.assertEqual(self.get(a), blank)
            self.assertEqual(self.keys(a), [key])
            path.unlink()
            path.symlink_to("original.txt")

    def test_grant_replacement_and_root(self):
        a = self.grant
        blank = drafts.exchange(self.store, a, self.get(a), a)
        (key,) = self.keys(a)
        old = self.base / "old"
        self.root.rename(old)
        self.root.mkdir()
        with self.assertRaises(Reject):
            self.keys(a)
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, blank, a, key)
        with self.store.tx() as db:
            fresh = self.store.grant(
                db, "workbench", self.project, "Lab", self.root, True, False, workbench=True
            )
            self.assertFalse(db.execute("SELECT 1 FROM desktop_drafts WHERE grantID=?", (a,)).fetchone())
        self.assertNotEqual(a, fresh)
        self.assertEqual(self.keys(fresh), [])
        with self.assertRaises(Reject):
            drafts.exchange(self.store, fresh, self.get(fresh), fresh, key)

    def test_bad_target_and_conflicting_writer(self):
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, self.home, uid())
        self.assertEqual(self.get(), self.home)
        self.assertEqual(self.keys(), [])
        blank = drafts.exchange(self.store, None, self.home, None)
        stale = self.keys()[0]
        updated = wb.draft(self.store, None, None, dict(blank, content="newer"))
        for chosen in (stale, None):
            with self.assertRaises(Reject):
                drafts.exchange(self.store, None, dict(blank, content="late"), None, chosen)
        self.assertEqual(self.get(), updated)
        self.assertEqual(self.keys(), [stale])

    def park_changed(self, *, mixed=False, text=True):
        scope = self.grant
        refs = [self.first_file]
        if mixed:
            (self.root / "other.txt").write_text("keep")
            with self.store.tx() as db:
                grant = desktop_ops.binding(self.store, db, scope)
                refs.append(desktop_ops.read_attachment(grant, "other.txt")[0])
        old = dict(self.get(scope), files=refs, content="原稿📁字" if text else "",
                   taskMode="plan", anchor=4 if text else 0, cursor=int(text))
        empty = drafts.exchange(self.store, scope, old, scope)
        current = wb.draft(self.store, scope, None, dict(empty, content="active", cursor=5, anchor=1))
        key, = self.keys(scope)
        (self.root / "read.txt").unlink()
        self.store = Store(self.store.root)
        return old, current, key

    def review(self, current, key):
        with self.assertRaises(drafts.ChangedAttachments) as caught:
            drafts.exchange(self.store, self.grant, current, self.grant, key)
        self.assertEqual(self.get(self.grant), current)
        self.assertEqual(self.keys(self.grant), [key])
        return caught.exception.review

    def test_recover_only_confirmed_changes_and_retry(self):
        a = self.grant
        old, current, key = self.park_changed(mixed=True)
        first = self.review(current, key)
        (self.root / "read.txt").write_text("replacement")
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=first)
        review = self.review(current, key)
        self.assertNotEqual(review, first)
        restored = drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.store = Store(self.store.root)
        self.assertEqual(self.get(a), restored)
        self.assertEqual(restored["files"], old["files"][1:])
        self.assertNotIn(key, self.keys(a))
        back = drafts.exchange(self.store, a, restored, a, self.keys(a)[0])
        for field in drafts.FIELDS:
            self.assertEqual(back[field], current[field])
            if field != "files":
                self.assertEqual(restored[field], old[field])

    def test_text_copy_preserves_mixed_draft(self):
        a = self.grant
        old, current, key = self.park_changed(mixed=True)
        review = self.review(current, key)
        result = drafts.exchange(self.store, a, current, a, key, reviewed=review, text_only=True)
        self.assertEqual(result["files"], [])
        self.assertEqual(result["content"], old["content"])
        self.assertIn(key, self.keys(a))
        restored = drafts.exchange(self.store, a, result, a, key, reviewed=review)
        self.assertEqual(restored["files"], old["files"][1:])

    def test_removed_final_reference_keeps_active_editor(self):
        a = self.grant
        _, current, key = self.park_changed(text=False)
        review = self.review(current, key)
        self.assertIsNone(drafts.exchange(self.store, a, current, a, key, reviewed=review))
        self.assertEqual(self.keys(a), [])
        self.assertEqual(self.get(a), current)

    def test_review_rejects_other_scope_or_writer(self):
        a, b = self.grant, self.second
        _, current, key = self.park_changed(mixed=True)
        review = self.review(current, key)
        with self.assertRaises(Reject):
            drafts.exchange(self.store, b, self.get(b), b, key, reviewed=review)
        (self.root / "other.txt").unlink()
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        review = self.review(current, key)
        winner = wb.draft(self.store, a, None, dict(current, content="winner"))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(self.get(a), winner)
        self.assertEqual(self.keys(a), [key])

    def test_review_rejects_links_root_swap_and_lost_access(self):
        a = self.grant
        _, current, key = self.park_changed()
        review = self.review(current, key)
        path = self.root / "read.txt"
        path.symlink_to(self.other / "read.txt")
        with self.assertRaises(Reject) as link:
            drafts.exchange(self.store, a, current, a, key)
        self.assertNotIsInstance(link.exception, drafts.ChangedAttachments)
        path.unlink()
        self.root.rename(self.base / "old")
        self.root.mkdir()
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.root.rmdir()
        (self.base / "old").rename(self.root)
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0 WHERE grantID=?", (a,))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(self.get(a), current)

    def test_review_rejects_slot_or_attachment_only_change(self):
        a = self.grant
        _, current, key = self.park_changed()
        review = self.review(current, key)
        with self.store.tx() as db:
            wb._put(db, a, wb.FILES, dict(files=[self.first_file]))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(self.get(a)["files"], [self.first_file])
        with self.store.tx() as db:
            wb._remove(db, a, wb.FILES)
            data = db.execute("SELECT body FROM desktop_drafts WHERE task=?", (key,)).fetchone()[0]
            changed = drafts.encode(dict(drafts.decode(data), content="another draft"))
            db.execute("UPDATE desktop_drafts SET revision=?,body=? WHERE task=?",
                       (drafts.digest(changed), changed, key))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(self.get(a), current)
        self.assertEqual(self.keys(a), [key])

    def test_review_rolls_back_on_failed_save(self):
        a = self.grant
        old, current, key = self.park_changed()
        review = self.review(current, key)
        with self.store.tx() as db:
            db.execute("CREATE TRIGGER fail BEFORE INSERT ON desktop_drafts WHEN new.task='' "
                       "BEGIN SELECT RAISE(ABORT,'fail'); END")
        with self.assertRaises(sqlite3.IntegrityError):
            drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(self.review(current, key), review)
        with self.store.tx() as db:
            db.execute("DROP TRIGGER fail")
        restored = drafts.exchange(self.store, a, current, a, key, reviewed=review)
        self.assertEqual(restored["content"], old["content"])
        self.assertEqual(restored["files"], [])

    def test_transaction_failure(self):
        blank = drafts.exchange(self.store, None, self.home, None)
        key = self.keys()[0]
        current = wb.draft(self.store, None, None, dict(blank, content="keep me"))
        with self.store.tx() as db:
            db.execute(
                "CREATE TRIGGER refuse BEFORE INSERT ON desktop_drafts WHEN new.task='' "
                "BEGIN SELECT RAISE(ABORT,'fail'); END"
            )
        with self.assertRaises(sqlite3.IntegrityError):
            drafts.exchange(self.store, None, current, None, key)
        self.assertEqual(self.keys(), [key])
        self.assertEqual(self.get(), current)
        with self.store.tx():
            start = time.monotonic()
            with self.assertRaises(sqlite3.OperationalError):
                drafts.exchange(self.store, None, current, None, key)
            self.assertLess(time.monotonic() - start, 0.5)

    def test_corrupt_or_foreign(self):
        blank = drafts.exchange(self.store, None, self.home, None)
        key = self.keys()[0]
        with self.store.tx() as db:
            db.execute("UPDATE desktop_drafts SET body=? WHERE task=?", (b"{}", key))
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, blank, None, key)
        self.assertEqual(self.get(), blank)
        self.assertEqual(self.keys(), [key])
        with self.assertRaises(Reject):
            drafts.exchange(self.store, None, dict(blank, content="new"), None, "@files")
        with self.assertRaises(Reject):
            drafts.exchange(self.store, self.grant, self.home, self.grant)

    def test_project_added_from_picker_waits_for_fresh_list(self):
        import desktop

        w = desktop.Window.__new__(desktop.Window)
        w.root, w.project, w.page, w.generation = self.store.root, self.grant, "task", 1
        w.busy = w.closed = w.loading = w.composing = w.inspector_open = w.compact_detail = False
        w.temp = w.snapshot = w.task = w.pending_save = None
        w.goals, w.preferences = NS(creating=False), dict(mode="agent")
        w.earlier = NS(review=lambda: None)
        w.edit = wb.draft(self.store, w.project, None, dict(
            self.get(w.project), files=[self.first_file], taskMode="plan", operationID=uid()))
        w.files = w.edit["files"]
        w.contents = lambda: w.edit["content"]
        w.draft_values = lambda: w.edit.copy()
        w.flush = Mock(return_value=True)
        for name in ("input", "banner", "_switch", "library", "task_files", "space_files",
                     "sidebar", "render", "plan_actions", "inspector"):
            setattr(w, name, Mock())
        pending = []
        w.async_call = lambda job, done: pending.append((job, done))

        def state(**_):
            with self.store.tx() as db:
                return wb.state(self.store, db, desktop=True)

        w.call = state
        w.state = state()
        folder = self.base / "new" / self.root.name
        folder.mkdir(parents=True)
        gtk = Mock()
        gtk.Window.list_toplevels.return_value = []
        gtk.FileChooserWidget.return_value.get_file.return_value.get_path.return_value = str(folder)
        w.modal = Mock(return_value=(Mock(), Mock()))
        actions = {}

        def button(title, action, *_args, **_kwargs):
            actions[title] = action
            return Mock()

        with patch.multiple(desktop, create=True, gtk=gtk, button=button, label=Mock(), tr=lambda en, zh: en):
            w.recovery = drafts.Recovery(w, desktop)
            w.pick_project()
            actions["Add project"]()
            actions["Allow"]()
            grant, granted = pending.pop()
            w.refresh()
            read, finish = pending.pop()
            stale = read()
            target = grant()
            granted(target)
            finish(stale)
            w._switch.assert_not_called()
            read, finish = pending.pop()
            finish(read())
            w._switch.assert_called_once_with(target, None, False, prepared_home=self.get(target))
            self.assertEqual((self.get(target)["content"], self.get(target)["files"]), ("", []))
            key, = self.keys(self.grant)
            restored = drafts.exchange(self.store, self.grant, self.get(self.grant), self.grant, key)
            for field in drafts.FIELDS:
                self.assertEqual(restored[field], w.edit[field])

    def test_sidebar_reuses_the_same_authorized_folder(self):
        import desktop

        w = desktop.Window.__new__(desktop.Window)
        w.root, w.project, w.page, w.generation = self.store.root, self.grant, "task", 1
        w.busy = w.closed = w.composing = False
        w.temp = w.task = None
        w.edit = self.get(self.grant)
        w.expanded = set()
        w.library, w.space_files, w.sidebar = Mock(), Mock(), Mock()
        w.space_files.permitted.return_value = {self.second: {}}
        w.flush, w.refresh, w.banner = Mock(return_value=True), Mock(), Mock()
        w.modal = Mock(return_value=(Mock(), Mock()))
        with self.store.tx() as db:
            w.state = wb.state(self.store, db, desktop=True)
        gtk, actions, pending = Mock(), {}, []
        gtk.Window.list_toplevels.return_value = []
        gtk.FileChooserWidget.return_value.get_file.return_value.get_path.return_value = str(self.other)
        w.async_call = lambda job, done: pending.append((job, done))

        def button(title, action, *_args, **_kwargs):
            actions[title] = action
            return Mock()

        with patch.multiple(desktop, create=True, gtk=gtk, button=button, label=Mock(), tr=lambda en, zh: en):
            w.recovery = drafts.Recovery(w, desktop)
            for change in ("none", "page", "revoke"):
                w.page = "task"
                w.add_project()
                actions["Allow"]()
                grant, granted = pending.pop()
                self.assertEqual(grant(), self.second)
                if change == "page":
                    w.page = "center"
                if change == "revoke":
                    with self.store.tx() as db:
                        db.execute("DELETE FROM grants WHERE grantID=?", (self.second,))
                granted(self.second)
                if change == "none":
                    self.assertIn(self.second, w.expanded)
                    w.library.space.assert_called_once_with(self.second)
                    w.library.space.reset_mock()
                else:
                    w.library.space.assert_not_called()
                self.assertEqual(w.project, self.grant)
                self.assertEqual(self.get(self.grant), w.edit)

    def test_new_project_keeps_the_hidden_draft_with_its_owner(self):
        b = self.second
        wb.draft(self.store, b, None, dict(self.get(b), files=[self.second_file]))
        for page in ("files", "tools", "center", "creative", "task"):
            for source in (None, self.grant):
                with self.subTest(page=page, source=source):
                    original = dict(self.get(source), files=[self.first_file] if source else [],
                                    cursor=4, anchor=1, taskMode="plan", operationID=uid())
                    row = wb.draft(self.store, source, None, original)
                    w = NS(
                        root=self.store.root, page=page, task=None, temp=None, project=source, edit=row,
                        state=True, compact_detail=page == "task",
                        closed=False, busy=False, composing=False, goals=NS(creating=False), preferences=dict(mode="agent"),
                        scope_available=lambda *_: True, copy_guard=Mock(return_value=True), cancel_save=Mock(),
                        contents=lambda: row["content"], files=row["files"], draft_values=lambda: row,
                        select=Mock(), _switch=Mock(),
                    )
                    ui = Mock()
                    ui.gtk.Window.list_toplevels.return_value = []
                    recovery = drafts.Recovery(w, ui)
                    recovery.new(b)
                    self.assertEqual(self.keys(source), [])
                    w._switch.assert_not_called()
                    w.copy_guard.return_value = False
                    recovery.new(b)
                    w.select.assert_not_called()
                    w._switch.assert_called_once_with(b, None, False, prepared_home=self.get(b))
                    target = self.get(b)
                    self.assertEqual((target["content"], target["taskMode"], target["files"]),
                                     ("", "agent", [self.second_file]))
                    key, = self.keys(source)
                    restored = drafts.exchange(self.store, source, self.get(source), source, key)
                    for field in drafts.FIELDS:
                        self.assertEqual(restored[field], row[field])

    def test_empty_home_from_toolbox_checks_revision_without_parking(self):
        import desktop

        w = desktop.Window.__new__(desktop.Window)
        w.root, w.page, w.project = self.store.root, "tools", None
        w.closed = w.busy = w.composing = False
        w.task = w.temp = None
        w.goals = NS(creating=False)
        w.state = dict(ordinaryTasks=True, projects=[dict(id=self.second)])
        w.edit = wb.draft(self.store, None, None, dict(
            self.home, content="", cursor=0, anchor=0, taskMode="plan"))
        w.contents, w.files = lambda: "", []
        w.flush = Mock(return_value=True)
        w._switch, w.banner = Mock(), Mock()
        ui = Mock()
        ui.gtk.Window.list_toplevels.return_value = []
        w.recovery = drafts.Recovery(w, ui)
        w.recovery.new(self.second)
        w._switch.assert_called_once_with(self.second, None, False, prepared_home=self.get(self.second))
        self.assertEqual(self.get(self.second)["taskMode"], "plan")
        self.assertEqual(self.keys(), [])
        w._switch.reset_mock()
        saved = wb.draft(self.store, None, None, dict(w.edit, content="Newer", operationID=uid()))
        w.recovery.new(self.second)
        w._switch.assert_not_called()
        self.assertEqual(self.get(), saved)
        self.assertEqual(self.keys(), [])

    def test_explicit_new_only(self):
        w = NS(
            state={"ordinaryTasks": True},
            closed=False,
            busy=False,
            composing=False,
            scope_available=lambda *_: True,
            project=None,
            task=None,
            page="task",
            edit=self.home,
            temp=None,
            compact_detail=False,
            goals=NS(creating=False),
            contents=lambda: "draft",
            input=Mock(),
            files=[],
            select=Mock(),
        )
        ui = Mock()
        ui.gtk.Window.list_toplevels.return_value = []
        c = drafts.Recovery(w, ui)
        c.commit = Mock()
        for name, value in (("edit", None), ("busy", True), ("composing", True), ("closed", True)):
            with patch.object(w, name, value):
                c.new()
        w.select.assert_not_called()
        for name, value in (
            ("page", "center"),
            ("page", "files"),
            ("task", uid()),
            ("temp", True),
            ("compact_detail", True),
        ):
            with patch.object(w, name, value):
                c.new()
        self.assertEqual(w.select.call_count, 5)
        c.commit.assert_not_called()
        c.new(self.grant)
        c.commit.assert_called_once_with(self.grant)
        w.project = self.grant
        w.edit = self.get(self.grant)
        c.new()
        c.commit.assert_called_with(None)
        c.commit.reset_mock()
        w.scope_available = lambda state, project: project is not None
        c.new()
        c.commit.assert_not_called()
        w.select.assert_called_with(None)

    def test_project_to_personal(self):
        a = self.grant
        src = dict(self.get(a), files=[self.first_file])
        result = drafts.exchange(self.store, a, src, None)
        self.assertIsNone(result["project"])
        self.assertFalse(result["content"] or result["files"] or self.keys())
        self.assertEqual(len(self.keys(a)), 1)
        recovered = drafts.exchange(self.store, a, self.get(a), a, self.keys(a)[0])
        self.assertEqual(recovered["files"], src["files"])
        self.assertEqual(recovered["content"], src["content"])


if __name__ == "__main__":
    unittest.main()
