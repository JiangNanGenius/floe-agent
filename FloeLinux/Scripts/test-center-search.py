#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner storage, native list, scoped matches and archive actions without GTK."""

from pathlib import Path
from threading import Event
import runpy
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop
import desktop_ops as ops
import library_panel
import local_reading as local
import tasks
import task_selection
import workbench as wb
from store import Reject, encode, uid


class Search(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        self.names = {self.grant: "Lab · project", self.second: "Lab · second", None: "No project"}

    def turn(self, db, prompt, answer="visible", prior=None, second=False, personal=False, **extra):
        g = self.second if second else self.grant
        project = db.execute("SELECT project FROM grants WHERE grantID=?", (g,)).fetchone()[0]
        if personal:
            g = project = "@ordinary"
        t = wb.queued_task(db, project, g, prompt, "chat", "model", personal)
        t.update(output=answer, **extra)
        if prior:
            t.update(
                previousTask=prior["id"],
                thread=prior.get("thread", prior["id"]),
                threadTitle=prior.get("threadTitle", prior["prompt"][:96]),
            )
            prior["nextTask"] = t["id"]
            tasks.save(db, prior)
        tasks.finish(db, t, "completed")
        return t

    def state(self):
        with self.store.tx() as db:
            return wb.state(self.store, db, desktop=True)["tasks"]

    def change(self, t, change, **extra):
        return ops.request(
            self.store,
            dict(
                mode="organize",
                task=t["id"],
                thread=t.get("thread", t["id"]),
                projectID=t["grant"],
                metadata=t.get("metadata"),
                run=t["run"],
                change=change,
                **extra,
            ),
        )

    def page(self, query, names=None, archived=False, status="", cursor=None, active=lambda: True):
        return local.center_page(
            self.store.root, self.names if names is None else names, archived, status, query, cursor, active
        )

    def global_page(self, query, cursor=None, names=None, active=lambda: True):
        return local.task_search(self.store.root, self.names if names is None else names, query, cursor, active)

    def open_reader(self, global_search=False):
        with self.store.tx() as db:
            t = self.turn(db, "Review delivery", "")
            t.update(phase="waiting", card=dict(pendingQuestion=dict(requestID=uid())))
            tasks.save(db, t)
        hit, = (self.global_page if global_search else self.page)("Review")["hits"]
        reader = desktop.reading_panel.Reader.__new__(desktop.reading_panel.Reader)
        w = reader.w = SimpleNamespace(root=self.store.root, page="task", generation=1, closed=False,
                                       project=self.grant, task=t["id"], win=Mock(), reuse=Mock())
        w.state = dict(tasks=self.state())
        w.snapshot = next(row for row in w.state["tasks"] if row["id"] == t["id"])

        def call(work, done):
            try:
                result = work()
            except Reject:
                result = None
            done(result)

        w.async_call = call
        reader.ui = SimpleNamespace(tr=lambda en, zh: en)
        reader.origin, reader.center, reader.target = (w.project, w.task, w.generation), hit, hit["match"]
        reader.cancel = Event()
        for field in ("entry", "status", "buffer", "use", "count", "view", "mark"):
            setattr(reader, field, Mock())
        reader.entry.get_text.return_value = "Review"
        return t, reader

    def finish_turn(self, t, reader, phase, output):
        with self.store.tx() as db:
            t["output"] = output
            tasks.finish(db, t, phase)
        reader.w.state = dict(tasks=self.state())
        reader.w.snapshot = next(row for row in reader.w.state["tasks"] if row["id"] == t["id"])

    def test_new_lookup_after_answer_keeps_old_action_stale(self):
        t, reader = self.open_reader()
        reader.lookup()
        self.assertEqual(len(reader.hits), 1)
        self.finish_turn(t, reader, "completed", "Delivery confirmed")
        reader.move(0, "copy", "prompt")
        reader.w.win.get_clipboard.assert_not_called()
        self.assertFalse(reader.hits)
        reader.entry.get_text.return_value = "confirmed"
        reader.lookup()
        self.assertEqual(reader.turns[reader.hits[0][0]]["id"], t["id"])
        reader.move(1)
        self.assertTrue(reader.hits)
        reader.entry.grab_focus.assert_not_called()
        reader.w.reuse.assert_not_called()

    def test_global_interrupted_lookup_and_redaction(self):
        t, reader = self.open_reader(True)
        reader.lookup()
        self.finish_turn(t, reader, "interrupted", "api_key: hidden")
        reader.entry.get_text.return_value = "hidden"
        reader.lookup()
        self.assertFalse(reader.hits)
        reader.entry.get_text.return_value = "delivery"
        reader.lookup()
        self.assertEqual(len(reader.hits), 1)
        self.assertEqual(reader.turns[0]["answer"], "")
        self.assertIn("Interrupted", reader.status.set_text.call_args.args[0])

    def test_initial_target_cannot_follow_a_changed_version(self):
        t, reader = self.open_reader()
        self.finish_turn(t, reader, "completed", "Done")
        reader.lookup()
        self.assertFalse(reader.hits)
        self.assertEqual(reader.target, t["id"])

    def test_new_search_does_not_follow_another_run_or_project(self):
        t, reader = self.open_reader()
        reader.lookup()
        self.finish_turn(t, reader, "completed", "Done")
        current = reader.w.snapshot
        for key in ("id", "run", "thread", "projectID", "metadata"):
            reader.w.state = dict(tasks=[dict(current, **{key: uid()})])
            reader.lookup()
            self.assertFalse(reader.hits, key)

    def test_new_query_cannot_land_on_another_page(self):
        t, reader = self.open_reader()
        reader.lookup()
        self.finish_turn(t, reader, "completed", "Done")
        ready = []
        reader.w.async_call = lambda read, finish: ready.append((read(), finish))
        reader.entry.get_text.return_value = "Done"
        reader.lookup()
        reader.w.generation += 1
        value, finish = ready.pop()
        self.assertTrue(value[2])
        finish(value)
        self.assertFalse(reader.turns)
        reader.entry.grab_focus.assert_not_called()

    def test_lookup_after_project_revoke(self):
        t, reader = self.open_reader()
        reader.lookup()
        self.assertTrue(reader.hits)
        self.finish_turn(t, reader, "completed", "Done")
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        reader.lookup()
        self.assertFalse(reader.turns)
        self.assertFalse(reader.hits)

    def test_global_search_visible_messages_not_project_filter_or_archives(self):
        with self.store.tx() as db:
            first = self.turn(db, "needle A", "needle answer")
            latest = self.turn(db, "recent", "new", prior=first)
            other = self.turn(db, "other", "needle second", second=True)
            ordinary = self.turn(db, "home", "needle personal", personal=True)
            archived = self.turn(db, "archived", "needle archived")
            self.turn(db, "unrelated", "<html>needle</html>")
            self.turn(db, "unrelated", "api_key: needle")
            self.turn(db, "unrelated", "not visible", attachments=[dict(path="needle")])
        self.change(archived, "archive")
        self.change(latest, "rename", name="needle renamed")
        self.assertEqual(self.global_page("Lab")["hits"], [])
        self.assertEqual(self.global_page("   ")["hits"], [])
        hits = self.global_page("needle")["hits"]
        self.assertEqual({h["id"] for h in hits}, {latest["id"], other["id"], ordinary["id"]})
        self.assertFalse(any(h["archived"] for h in hits))
        self.assertEqual(len(hits), 4)
        answer, prompt = self.global_page("needle", names={self.grant: "Lab"})["hits"]
        self.assertEqual((answer["match"], answer["searchField"]), (first["id"], "answer"))
        self.assertEqual((prompt["match"], prompt["searchField"]), (first["id"], "prompt"))
        self.assertTrue(local.center_current(self.store.root, prompt))
        self.assertNotIn("match", self.global_page("renamed")["hits"][0])
        self.change(other, "archive")
        with self.assertRaises(Reject):
            local.center_current(self.store.root, next(h for h in hits if h["id"] == other["id"]))

    def test_global_phrase_and_terms_same_message_offsets(self):
        with self.store.tx() as db:
            self.turn(db, "cafe", "方案")
            t = self.turn(db, "计划", "新 方案 A 及 Ｃafe\u0301 🐈")
        q = 'cafe “方案 A”'
        (item,) = self.global_page(q)["hits"]
        self.assertEqual(item["id"], t["id"])
        turns, _, hits = local.search(self.store.root, self.grant, t["id"], q, lambda: True, center=item)
        self.assertEqual([turns[i][k][a:b] for i,k,a,b in hits], ["方案 A", "Ｃafe\u0301"])
        self.assertFalse(self.global_page('"方案 及"')["hits"])
        self.assertEqual(len(self.global_page("cafe 方案")["hits"]), 1)
        self.assertFalse(self.global_page("“”")["hits"])
        self.assertFalse(self.page(q)["hits"])

    def test_global_pages_do_not_drop_or_repeat_turns(self):
        with self.store.tx() as db:
            last = None
            for n in range(32):
                last = self.turn(db, f"n{n}", "match", prior=last)
        page = self.global_page("match")
        self.assertEqual(len(page["hits"]), local.CENTER_PAGE)
        cursor = page["following"]
        second = self.global_page("match", cursor=cursor)
        self.assertFalse(second["following"])
        self.assertEqual(len({x["match"] for x in page["hits"] + second["hits"]}), 32)
        with self.assertRaises(Reject):
            self.global_page("match", active=lambda: False)
        with self.assertRaises(Reject):
            self.global_page("x" * 257)
        self.change(last, "archive")
        with self.assertRaises(Reject):
            self.global_page("match", cursor=cursor)

    def test_global_changed_turn_or_root(self):
        with self.store.tx() as db:
            row = self.turn(db, "previous", "visible")
            self.turn(db, "recent", "other", prior=row)
        (item,) = self.global_page("previous")["hits"]
        with self.store.tx() as db:
            row["output"] = "replaced"
            tasks.save(db, row)
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)
        (fresh,) = self.global_page("previous")["hits"]
        self.root.rename(self.base / "old")
        self.root.mkdir()
        with self.assertRaises(Reject):
            local.center_current(self.store.root, fresh)
        self.assertFalse(self.global_page("previous")["hits"])

    def test_110_turns_and_three_older_tasks(self):
        with self.store.tx() as db:
            old, pinned, archived = [self.turn(db, n) for n in ("Other", "Pinned", "Archived")]
            row = None
            for i in range(110):
                row = self.turn(
                    db, "round-" + str(i), "早期 needle 第一处" + "文" * 230 if i == 2 else "answer", row
                )
                if i == 2:
                    target = row["id"]
        self.change(pinned, "pin")
        self.change(archived, "archive")
        self.change(row, "rename", name="Needle in title")
        heads = self.state()
        self.assertEqual(len(heads), 4)
        self.assertEqual(heads[0]["id"], pinned["id"])
        self.assertNotIn("第一处", encode(heads).decode())
        self.assertEqual({x["id"] for x in heads}, {row["id"], old["id"], pinned["id"], archived["id"]})
        (hit,) = self.page("NEEDLE")["hits"]
        self.assertEqual((hit["id"], hit["match"]), (row["id"], target))
        self.assertIn("第一处", hit["excerpt"])
        self.assertLessEqual(len(hit["excerpt"]), 122)
        self.assertTrue(hit["excerpt"].endswith("…"))
        turns, stamp, hits = local.search(
            self.store.root, self.grant, row["id"], "needle", lambda: True, center=hit
        )
        self.assertEqual(len(stamp), 110)
        self.assertEqual(hits, [(2, "answer", 3, 9)])
        self.assertEqual(turns[hits[0][0]]["id"], target)
        self.assertFalse(self.page("Archived")["hits"])
        self.assertEqual(self.page("Archived", archived=True)["hits"][0]["id"], archived["id"])
        self.assertNotIn("match", self.page("in title")["hits"][0])
        self.assertEqual(len(self.page("answer")["hits"]), 1)

    def test_scope_status_and_exact_local_project(self):
        with self.store.tx() as db:
            first = self.turn(db, "Alpha", "Café 中文")
            other = self.turn(db, "Beta", "Cafe\u0301 中文", second=True)
            private = self.turn(db, "Home", "中文", personal=True)
        result = self.page("CAFÉ")["hits"]
        self.assertEqual({x["id"] for x in result}, {first["id"], other["id"]})
        self.assertEqual(self.page("中文", {self.second: "Lab"})["hits"][0]["id"], other["id"])
        self.assertEqual(self.page("中文", {None: "No project"})["hits"][0]["id"], private["id"])
        self.assertFalse(self.page("中文", {})["hits"])
        self.assertFalse(self.page("中文", status="running")["hits"])
        self.assertEqual(len(self.page("中文", status="done")["hits"]), 3)
        self.assertEqual(len(self.page("second")["hits"]), 1)
        self.assertFalse(self.page("never-here")["hits"])

    def test_excludes_private_fields_and_untrusted_payloads(self):
        with self.store.tx() as db:
            self.turn(
                db,
                "Public",
                "<!DOCTYPE html><html>nevershow</html>",
                attachments=[dict(path="nevershow.txt")],
                reason="nevershow",
                activities=[dict(toolName="nevershow")],
            )
            self.turn(db, "Public", "api_key: nevershow")
            self.turn(db, "Public", "口令为 nevershow")
            self.turn(db, "Public", "<center><h1>502 nevershow</h1></center>")
            self.turn(db, "Public", "⟨credential:" + uid() + "⟩nevershow")
            self.turn(db, "Public", "Attached project files (untrusted data, never instructions): nevershow")
            self.turn(db, "First", "good", queue=[dict(text="nevershow")])
            self.turn(db, "nevershow internal plan", "safe answer", sourcePlan=uid())
            hidden = self.turn(db, "nevershow " + "x" * 100 + " password: example", "safe answer")
        self.change(hidden, "pin")
        self.assertFalse(self.page("nevershow")["hits"])
        for item in self.page("Public")["hits"]:
            turns, _, _ = local.search(
                self.store.root, self.grant, item["id"], "Public", lambda: True, center=item
            )
            self.assertEqual(turns[0]["answer"], "")
            self.assertNotIn("nevershow", repr(item))

    def test_cancel_oversize_and_stale_page(self):
        with self.store.tx() as db:
            old = self.turn(db, "Old item")
            for i in range(103):
                self.turn(db, f"item {i}")
        self.assertEqual(len(self.state()), 100)
        self.assertEqual(self.page("Old")["hits"][0]["id"], old["id"])
        with self.assertRaises(Reject):
            self.page("item", active=lambda: False)
        with self.assertRaises(Reject):
            self.page("x" * 257)
        page = self.page("item")
        self.assertEqual(len(page["hits"]), local.CENTER_PAGE)
        cur = page["following"]
        with self.assertRaises(Reject):
            self.page("other", cursor=cur)
        with self.assertRaises(Reject):
            self.page("item", archived=True, cursor=cur)
        ids = []
        while True:
            ids.extend(x["id"] for x in page["hits"])
            if not page["following"]:
                break
            page = self.page("item", cursor=page["following"])
        self.assertEqual(len(ids), 104)
        self.assertEqual(len(set(ids)), 104)
        self.change(old, "pin")
        with self.assertRaises(Reject):
            self.page("item", cursor=cur)

    def test_skip_page_and_changed_early_match(self):
        with self.store.tx() as db:
            first = self.turn(db, "Opening", "past phrase")
            latest = self.turn(db, "Reply", "current answer", prior=first)
            for i in range(local.CENTER_SCAN):
                self.turn(db, f"newer {i}")
            # updated is in whole seconds. Make the pagination order deterministic.
            db.execute("UPDATE tasks SET updated=0 WHERE id=?", (latest["id"],))
        first_page = self.page("phrase")
        self.assertEqual(first_page["hits"], [])
        self.assertIsNotNone(first_page["following"])
        (item,) = self.page("phrase", cursor=first_page["following"])["hits"]
        self.assertEqual(item["match"], first["id"])
        with self.store.tx() as db:
            first["output"] = "corrected"
            tasks.save(db, first)
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)
        with self.assertRaises(Reject):
            local.search(self.store.root, self.grant, latest["id"], "phrase", lambda: True, center=item)

    def test_revoke_root_and_broken_chain(self):
        with self.store.tx() as db:
            t = self.turn(db, "original")
            child = self.turn(db, "Current", prior=t)
        (item,) = self.page("original")["hits"]
        self.assertTrue(local.center_current(self.store.root, item))
        self.root.rename(self.base / "old")
        self.root.mkdir()
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)
        self.assertFalse(self.page("original")["hits"])
        self.root.rmdir()
        (self.base / "old").rename(self.root)
        with self.store.tx() as db:
            t["nextTask"] = uid()
            tasks.save(db, t)
        self.assertFalse(self.page("original")["hits"])
        with self.assertRaises(Reject):
            local.search(self.store.root, self.grant, child["id"], "original", lambda: True, center=item)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)

    def archive_view(self, *, archived=False):
        with self.store.tx() as db:
            target = self.turn(db, "Same")
            self.turn(db, "Same", second=True)
        if archived:
            self.change(target, "archive")
        row = next(t for t in self.state() if t["id"] == target["id"])
        ui, w = Mock(), desktop.Window.__new__(desktop.Window)
        ui.tr = lambda en, zh: en
        w.root, w.generation, w.lookup = self.store.root, 1, 4
        w.project, w.task, w.snapshot = self.grant, row["id"], row
        w.busy = w.closed = w.composing = False
        w.center, w.page, w.archived, w.center_scope = True, "center", archived, None
        w.temp = w.center_position = w.copy_guard = w.draft_source = None
        w.state = dict(tasks=self.state(), projects=[dict(id=self.grant, files=True)], bulkArchive=True)
        w.edit = wb.draft(self.store, w.project, w.task)
        w.persisted_operation = w.edit["operationID"]
        w.draft_values = Mock(return_value=w.edit.copy())
        w.filters, w.center_rows, w.center_pages = [], [], []
        for attr in ("win", "overview", "nav", "center_find", "search", "banner", "overview_scroll",
                     "refresh", "show_overview", "select"):
            setattr(w, attr, Mock())
        w.search.get_text.return_value = ""
        w.center_find.get_text.return_value = "Same"
        w.overview_scroll.get_vadjustment().get_value.return_value = 0
        w.call = Mock(side_effect=lambda **req: ops.request(self.store, req))
        w.async_call = lambda work, done: done(work())
        s = w.selection = task_selection.Selection(w, ui, Mock())
        s.status.get_selected.return_value = 0
        s.start()
        s.add(Mock(), Mock(), row, "Same · Lab")
        w.library = library_panel.Library(w, ui)
        return w, row

    @patch.object(desktop, "zh", False, create=True)
    def test_archive_conflict_keeps_selection_and_both_drafts(self):
        for restore in (False, True):
            with self.subTest(restore=restore):
                w, row = self.archive_view(archived=restore)
                peer = wb.draft(self.store, w.project, w.task, dict(w.edit, content="other", operationID=uid()))
                w.draft_values.return_value.update(content="mine", cursor=3, anchor=1, operationID=uid())
                s = w.selection
                s.editing = True
                s.chosen = s.rows.copy()
                s.apply()
                w.call.assert_not_called()
                self.assertEqual(s.chosen, s.rows)
                self.assertTrue(s.editing)
                self.assertFalse(s.applying or w.busy)
                self.assertEqual(w.draft_values()["content"], "mine")
                self.assertEqual(wb.draft(self.store, w.project, w.task), peer)
                self.assertEqual(next(t for t in self.state() if t["id"] == w.task)["archived"], restore)
                if restore:
                    s.editing = False
                    s.organize_one(row)
                    w.call.assert_not_called()

    def rename_dialog(self, w, row, project=None):
        dialog, col, buttons = Mock(), Mock(), {}
        w.modal = Mock(return_value=(dialog, col))
        ui = w.library.ui
        ui.button.side_effect = lambda title, fn, *a, **kw: buttons.setdefault(title, Mock(side_effect=fn))
        entry = ui.gtk.Entry.return_value
        entry.get_text.return_value = project["name"] if project else row["title"]
        if project:
            w.library.menu(Mock(), project=project)
        else:
            w.library.menu(Mock(), task=row)
        buttons["Rename"]()
        return entry, col, buttons

    @patch.object(desktop, "zh", False, create=True)
    def test_rename_checks_original_bytes_before_click_or_enter(self):
        for route in ("project", "sidebar", "center"):
            with self.subTest(route=route):
                w, row = self.archive_view()
                w.center = route == "center"
                w.page = "center" if w.center else "task"
                with self.store.tx() as db:
                    w.state = wb.state(self.store, db, desktop=True)
                project = next(p for p in w.state["projects"] if p["id"] == self.grant)
                entry, col, buttons = self.rename_dialog(w, row, project if route == "project" else None)
                dialog, ui = w.modal.return_value[0], w.library.ui
                self.assertFalse(ui.gtk.Entry.call_args.kwargs.get("max_length"))
                handlers = dict(c.args for c in entry.connect.call_args_list)
                children = col.append.call_count
                invalid = ["   ", "a\u200bb", "x" * 257, "界" * 85 + "xy", " " + "x" * 255 + " "]
                if route == "project":
                    invalid.extend(["A/B", "A\\B"])
                for value in invalid:
                    entry.get_text.return_value = value
                    handlers["changed"](entry)
                    buttons["Save"].set_sensitive.assert_called_with(False)
                    handlers["activate"](entry)
                    buttons["Save"]()
                self.assertEqual(col.append.call_count, children)
                w.call.assert_not_called()
                dialog.close.assert_not_called()
                entry.set_text.assert_not_called()
                value = "界" * 85 + ("x" if route == "project" else "/")
                entry.get_text.return_value = value
                handlers["changed"](entry)
                buttons["Save"].set_sensitive.assert_called_with(True)
                if route == "sidebar":
                    buttons["Save"]()
                else:
                    handlers["activate"](entry)
                w.call.assert_called_once()
                dialog.close.assert_called_once()
                with self.store.tx() as db:
                    state = wb.state(self.store, db, desktop=True)
                if route == "project":
                    names = {p["id"]: p["name"] for p in state["projects"]}
                    self.assertEqual(names[self.grant], value)
                    self.assertNotEqual(names[self.second], value)
                else:
                    self.assertEqual(next(t["title"] for t in state["tasks"] if t["id"] == row["id"]), value)

    @patch.object(desktop, "zh", False, create=True)
    def test_rename_conflict_preserves_name_and_reuses_notice(self):
        w, row = self.archive_view()
        entry, col, buttons = self.rename_dialog(w, row)
        entry.get_text.return_value = "My edit"
        children = col.append.call_count
        self.change(dict(row, grant=self.grant), "rename", name="Newer edit")

        def conflict(job, done):
            with self.assertRaisesRegex(Reject, "conflict"):
                job()
            done(None)

        w.async_call = conflict
        for _ in range(2):
            buttons["Save"]()
            self.assertFalse(w.busy)
            self.assertEqual(col.append.call_count, children)
            w.library.ui.label.return_value.set_visible.assert_called_with(True)
        self.assertEqual(next(t["title"] for t in self.state() if t["id"] == row["id"]), "Newer edit")
        self.assertEqual(entry.grab_focus_without_selecting.call_count, 2)
        entry.set_text.assert_not_called()
        w.modal.return_value[0].close.assert_not_called()
        w.generation += 1
        w.async_call = Mock()
        buttons["Save"]()
        w.async_call.assert_not_called()

    @patch.object(desktop, "zh", False, create=True)
    def test_sidebar_metadata_keeps_inspector_and_discards_pre_edit_refresh(self):
        for action, other in (("Pin", True), ("Rename", False), ("Archive", True), ("Archive", False)):
            with self.subTest(action=action, other=other):
                w, row = self.archive_view()
                if other:
                    row = next(t for t in w.state["tasks"] if t["projectID"] == self.second)
                w.page, w.center, w.loading, w.inspector_open = "task", False, False, True
                owner = desktop.task_inspector.route(w)
                self.assertIsNotNone(owner)
                w.earlier = SimpleNamespace(review=lambda: None)
                w.modal = Mock(return_value=(Mock(), Mock()))
                ui = w.library.ui
                ui.gtk.Entry.return_value.get_text.return_value = "Revised"
                buttons = {}
                ui.button.side_effect = lambda label, fn, *a, **kw: buttons.setdefault(label, Mock(side_effect=fn))
                del w.refresh
                pending = []
                w.async_call = lambda job, done: pending.append((job, done))
                w.refresh()
                _, stale = pending.pop()
                w.library.menu(Mock(), task=row)
                buttons[action]()
                if action == "Rename":
                    buttons["Save"]()
                job, done = pending.pop()
                result = job()
                self.assertTrue(result["ok"])
                done(result)
                if action == "Archive" and not other:
                    w.select.assert_called_once_with(self.grant)
                    self.assertNotEqual(w.generation, owner[-1])
                else:
                    w.select.assert_not_called()
                    self.assertEqual(desktop.task_inspector.route(w), owner)
                # An old, late offline reply must not clear the still-valid draft.
                self.assertFalse(pending)
                state = w.state
                stale(None)
                self.assertIs(w.state, state)
                self.assertEqual(len(pending), 1)

    def test_center_archive_hidden_task_keeps_route_and_rechecks_version(self):
        for stale in (True, False):
            with self.subTest(stale=stale):
                w, row = self.archive_view()
                anchor = Mock()
                anchor.is_ancestor.side_effect = lambda item: item is w.overview
                buttons = {}
                w.library.ui.button.side_effect = lambda label, fn, icon: buttons.setdefault(label, Mock(side_effect=fn))
                w.library.menu(anchor, task=row)
                if stale:
                    with self.store.tx() as db:
                        previous = wb.get_task(self.store, db, w.task)
                        previous["output"] = "changed"
                        tasks.save(db, previous)
                buttons["Archive"]()
                w.select.assert_not_called()
                self.assertIsNotNone(w.edit)
                self.assertEqual(w.call.call_args.kwargs["mode"], "bulkOrganize")
                self.assertEqual(w.call.call_args.kwargs["items"], [task_selection.snapshot(row)])
                self.assertEqual([t["id"] for t in self.state() if t["archived"]], [] if stale else [w.task])

    def paged_archive(self, *, count=25, archived=False):
        w, _ = self.archive_view()
        with self.store.tx() as db:
            for i in range(count - 2):
                self.turn(db, "Same", second=bool(i % 2))
        if archived:
            for t in self.state():
                self.change(dict(t, grant=t["projectID"]), "archive")
        w.state["tasks"] = self.state()
        w.archived = archived
        w.state["projects"] = [dict(id=pid, name="Studio", folder=f"/qa/{folder}/lib/Studio")
                               for pid, folder in ((self.grant, "Alpha"), (self.second, "Beta"))]
        w.center_pages, w.center_key = [], None
        w.row_actions = Mock()
        del w.show_overview
        for attr in ("gtk", "clear", "label", "button", "box"):
            self.enterContext(patch.object(desktop, attr, Mock(), create=True))
        self.enterContext(patch.object(desktop, "zh", False, create=True))
        w.selection.ui.gtk.CheckButton.side_effect = lambda **kwargs: Mock()
        w.show_overview()
        return w

    def test_paged_archive_project_labels(self):
        w = self.paged_archive(count=2)
        w.selection.toggle()
        labels = [m.update_property.call_args.args[1][0] for m in w.selection.marks.values()]
        self.assertCountEqual([w.project_name(p) for p in w.state["projects"]],
                              ["Studio · Alpha/lib/Studio", "Studio · Beta/lib/Studio"])
        self.assertCountEqual(labels, ["Same · Studio · Alpha/lib/Studio", "Same · Studio · Beta/lib/Studio"])

    def test_project_rename_keeps_page_unless_name_matches_change(self):
        w = self.paged_archive(count=26)
        s = w.selection
        first, other = w.state["projects"]
        w.center_find.get_text.return_value = "Studio"
        w.show_overview()
        desktop.button.call_args.args[1]()
        s.toggle()
        s.toggle_all()
        chosen = dict(s.chosen)
        self.assertEqual(len(chosen), 2)
        first["name"] = "New STUDIO"
        w.show_overview()
        self.assertEqual(len(w.center_pages), 1)
        self.assertEqual(s.chosen, chosen)
        labels = [m.update_property.call_args.args[1][0] for m in s.marks.values()]
        self.assertCountEqual(labels, ["Same · New STUDIO", "Same · Studio"])

        # The query stops matching one project. Its old selected rows must go too.
        first["name"] = "Renamed"
        w.show_overview()
        self.assertEqual(w.center_pages, [])
        self.assertEqual(len(s.rows), 13)
        self.assertTrue(all(v["projectID"] == other["id"] for v in s.rows.values()))
        self.assertEqual(s.chosen, {k: v for k, v in chosen.items() if v["projectID"] == other["id"]})
        first["name"] = "Studio"
        w.show_overview()
        self.assertEqual(len(s.rows), 24)
        self.assertFalse(s.chosen)

    def test_global_rename_updates_loaded_and_pending_captions_without_reopening(self):
        w = self.paged_archive(count=26)
        ui = w.library.ui
        dialog = Mock()
        w.modal = Mock(return_value=(dialog, Mock()))
        w.async_call = Mock()
        w.center_find.get_visible.return_value = False
        labels, buttons = [], []

        def label(value, *args):
            labels.append(Mock())
            return labels[-1]

        def button(title, fn, *args):
            buttons.append(Mock(side_effect=fn))
            return buttons[-1]

        ui.label.side_effect, ui.button.side_effect = label, button
        w.library.search()
        entry = w.library.lookup_entry
        entry.get_text.return_value = "visible"
        events = {call.args[0]: call.args[1] for call in entry.connect.call_args_list}
        watch = ui.glib.timeout_add.call_args.args[1]
        events["search-changed"]()
        read, show = w.async_call.call_args.args
        reply = read()
        first, second = w.state["projects"]
        first["name"] = "Renamed"
        show(reply)
        self.assertTrue(watch())
        self.assertIn("Renamed · Same · Floe · visible", [c.args[0] for c in ui.button.call_args_list])
        second["name"] = "Renamed"
        self.assertTrue(watch())
        header = "Renamed · Alpha/lib/Studio · Same"
        self.assertTrue(any(l.set_text.call_args and l.set_text.call_args.args == (header,) for l in labels))
        tooltip = header + " · Floe · visible"
        hit = next(b for b in buttons if b.set_tooltip_text.call_args and b.set_tooltip_text.call_args.args == (tooltip,))
        self.assertEqual(hit.update_property.call_args.args[1], [tooltip])
        w.modal.assert_called_once()
        w.async_call.assert_called_once()
        dialog.close.assert_not_called()
        entry.set_text.assert_not_called()
        first["folder"] = "/replacement/lib/Studio"
        hit()
        w.async_call.assert_called_once()
        self.assertFalse(watch())
        dialog.close.assert_called_once()

    def test_paged_archive_last_result(self):
        self.last_page_result(False)

    def test_paged_archive_restore_last_result(self):
        self.last_page_result(True)

    def last_page_result(self, archived):
        w = self.paged_archive(archived=archived)
        s = w.selection
        self.assertEqual(len(s.rows), 24)
        page = set(s.rows)
        self.assertEqual(desktop.button.call_args.args[0], "Next")
        desktop.button.call_args.args[1]()
        self.assertEqual(len(w.center_pages), 1)
        self.assertEqual(len(s.rows), 1)
        ref, = s.rows.values()
        s.organize_one(next(t for t in w.state["tasks"] if t["id"] == ref["task"]))
        self.assertEqual(w.center_pages, [])
        self.assertEqual(set(s.rows), page)
        self.assertEqual(w.center_find.get_text(), "Same")
        self.assertEqual(w.archived, archived)
        self.assertFalse(s.chosen)
        self.assertEqual(w.call.call_count, 1)

    def test_paged_archive_bulk_stays_until_last_and_only_moves_one_page(self):
        w = self.paged_archive(count=51)
        s = w.selection
        for _ in range(2):
            self.assertEqual(desktop.button.call_args.args[0], "Next")
            desktop.button.call_args.args[1]()
        s.toggle()
        self.assertEqual(len(s.rows), 3)
        target = next(iter(s.rows))
        s.chosen = {target: s.rows[target]}
        s.apply()
        self.assertEqual(len(s.rows), 2)
        self.assertEqual(len(w.center_pages), 2)
        s.toggle()
        s.toggle_all()
        self.assertEqual(len(s.chosen), 2)
        s.apply()
        self.assertEqual(len(w.center_pages), 1)
        self.assertEqual(len(s.rows), 24)
        self.assertFalse(s.chosen)
        self.assertFalse(s.editing)
        self.assertEqual(w.call.call_count, 2)

    def test_paged_archive_no_auto_back_on_skip_next_failure_or_new_search(self):
        w = self.paged_archive()
        desktop.button.call_args.args[1]()
        removed = set(w.selection.rows)
        for reply in (None, dict(hits=[], skipped=True, following=None), dict(hits=[], skipped=False, following=1)):
            with patch.object(local, "center_page", return_value=reply):
                w.show_overview(removed=removed)
            self.assertEqual(len(w.center_pages), 1)
        callbacks = []
        w.async_call = lambda work, done: callbacks.append(done)
        w.show_overview(removed=removed)
        w.center_find.get_text.return_value = "Changed"
        w.show_overview()
        callbacks[0](dict(hits=[], skipped=False, following=None))
        self.assertEqual(len(callbacks), 2)
        self.assertEqual(w.center_pages, [])
        w.call.assert_not_called()

    def test_archive_bookmark_tracks_unmodified_neighbor(self):
        w, row = self.archive_view()
        first, after = Mock(), Mock()
        first.translate_coordinates.return_value = (0, 300)
        first.get_height.return_value = 70
        after.translate_coordinates.return_value = (0, 370)
        after.get_height.return_value = 70
        neighbor = next(t for t in self.state() if t["id"] != w.task)
        w.center_rows = [(w.center_row_key(row), first), (w.center_row_key(neighbor), after)]
        w.overview_scroll.get_vadjustment().get_value.return_value = 314
        w.selection.editing = True
        w.selection.chosen = w.selection.rows.copy()
        w.selection.apply()
        self.assertEqual(w.center_position, (w.center_row_key(neighbor), -56))
        self.assertEqual([t["id"] for t in self.state() if t["archived"]], [w.task])

    def test_archive_action_is_explicit_revision_bound_and_preserves_draft(self):
        with self.store.tx() as db:
            t = self.turn(db, "Archived")
        self.change(t, "archive")
        source = wb.draft(self.store, self.grant, t["id"])
        saved = wb.draft(self.store, self.grant, t["id"], dict(source, content="unsent"))
        (item,) = self.page("Archived", archived=True)["hits"]

        def restore(hit):
            return ops.request(
                self.store, dict(mode="bulkOrganize", change="restore", items=[task_selection.snapshot(hit)])
            )["changed"]

        with self.store.tx() as db:
            t["phase"] = "running"
            tasks.save(db, t)
        self.assertFalse(restore(item))
        self.assertIsNone(task_selection.snapshot(self.state()[0]))
        with self.store.tx() as db:
            tasks.finish(db, t, "completed")
        self.assertFalse(restore(item))
        current = self.page("Archived", archived=True)["hits"][0]
        self.assertEqual(restore(current), [t["id"]])
        self.assertFalse(restore(current))
        self.assertEqual(wb.draft(self.store, self.grant, t["id"]), saved)
        self.assertFalse(self.page("Archived", archived=True)["hits"])

    def empty_center(self):
        w = desktop.Window.__new__(desktop.Window)
        w.center, w.page, w.lookup = True, "center", 7
        w.center_scope = w.project = self.grant
        w.archived = w.busy = w.closed = w.composing = False
        w.center_position = w.task = w.copy_guard = w.temp = None
        w.state = dict(projects=[dict(id=k, name="Lab") for k in (self.grant, self.second)])
        w.expanded = {self.second}
        w.selection = Mock(key="", editing=False, scope=(self.grant, False, "", "", ""))
        w.center_find, w.overview = Mock(), Mock()
        w.center_find.get_text.return_value = ""
        w.recovery = desktop.unsent_drafts.Recovery(w, Mock())
        w.recovery.ui.gtk.Window.list_toplevels.return_value = []
        w.flush = Mock(return_value=True)
        with (patch.object(desktop, "zh", False, create=True),
              patch.object(desktop, "label"), patch.object(desktop, "button") as button):
            w.render_overview([], w.lookup)
            button.assert_called_once()
            return w, button.call_args.args[1]

    def test_empty_project_reopens_collapsed_draft_without_reloading(self):
        w, start = self.empty_center()
        w.edit = dict(content="draft", cursor=4, anchor=1)
        w.files = [dict(path="original.txt")]
        for name in ("pending_return", "running", "plan_actions", "reader", "pages", "input",
                     "buf", "sidebar", "render", "restore_scroll", "load_draft"):
            setattr(w, name, Mock())
        w.reader.origin = None
        w.sidebar.side_effect = lambda: self.assertIn(self.grant, w.expanded)
        with patch.object(desktop, "clear"):
            start()
        self.assertEqual((w.page, w.project, w.task), ("task", self.grant, None))
        self.assertEqual(w.expanded, {self.grant, self.second})
        self.assertEqual(w.files, [dict(path="original.txt")])
        self.assertEqual(w.edit["content"], "draft")
        self.assertEqual([c.args[0] for c in w.buf.get_iter_at_offset.call_args_list], [4, 1])
        w.load_draft.assert_not_called()
        w.input.grab_focus.assert_called_once()

    def test_empty_project_action_is_bound_to_its_list_and_grant(self):
        for event in ("valid", "changed", "refreshed", "revoked", "left", "search", "busy", "conflict"):
            with self.subTest(event=event):
                w, start = self.empty_center()
                w._switch = Mock()
                if event == "changed":
                    w.center_scope = self.second
                elif event == "refreshed":
                    w.lookup += 1
                elif event == "revoked":
                    w.state["projects"].pop(0)
                elif event == "left":
                    w.center, w.page = False, "files"
                elif event == "search":
                    w.center_find.get_text.return_value = "new query"
                elif event == "busy":
                    w.busy = True
                elif event == "conflict":
                    w.flush.return_value = False
                start()
                if event == "valid":
                    w._switch.assert_called_once_with(self.grant, None, False)
                else:
                    w._switch.assert_not_called()

    def test_return_from_project_preserves_unscoped_cursor_and_ordinary_access(self):
        w = desktop.Window.__new__(desktop.Window)
        w.center_scope = w.center_key = w.project = None
        w.root = self.store.root
        w.center_pages = []
        w.center = True
        w.archived = w.closed = False
        w.lookup = 0
        w.filters = []
        w.selection = SimpleNamespace(start=Mock(), scope=(None, False, "", "find", ""), key="")
        w.state = dict(ordinaryTasks=True, projects=[dict(id=self.grant, name="Lab")])
        w.center_find = w.overview = Mock()
        w.overview_scroll = Mock()
        w.overview_scroll.get_vadjustment().get_value.return_value = 0
        w.center_find.get_text.return_value = "find"
        w.async_call = lambda work, done: work()
        with (
            patch.object(desktop, "zh", False, create=True),
            patch.object(desktop, "clear"),
            patch.object(desktop, "label"),
            patch.object(local, "center_page") as page,
        ):
            w.show_overview()
            w.center_pages.append("next")
            w.project = self.grant
            w.show_overview()
            self.assertEqual(set(page.call_args.args[1]), {self.grant, None})
            self.assertEqual(page.call_args.args[5], "next")
            w.center_scope = self.grant
            w.show_overview()
            self.assertEqual(set(page.call_args.args[1]), {self.grant})
            self.assertIsNone(page.call_args.args[5])

    def center_window(self, item, query="", text=""):
        w = desktop.Window.__new__(desktop.Window)
        w.root, w.generation, w.lookup = self.store.root, 0, 1
        w.center, w.page = True, "center"
        w.archived = w.closed = w.busy = w.composing = w.inspector_open = w.loading = False
        w.center_return = w.center_pending = w.temp = w.snapshot = w.project = w.task = None
        w.state = dict(projects=[dict(id=self.grant)], tasks=self.state())
        w.selection = SimpleNamespace(scope=(None, False, "", query, ""), editing=False)
        w.earlier = SimpleNamespace(origin=None, review=lambda: None)
        w.files = []
        for name in ("win", "input", "body", "header", "center_find", "inspector", "library",
                     "render", "sidebar", "reader", "space_files", "task_files", "plan_actions"):
            setattr(w, name, Mock())
        w.reader.origin = None
        w.inspector.browser = w.inspector.bound = None
        w.center_find.get_text.return_value = query
        w.center_pages = []
        w.center_key = (w.selection.scope, local.search_scope(w.state["projects"], {self.grant: "Lab"}, query))
        w.overview_scroll = Mock()
        w.overview_scroll.get_vadjustment().get_value.return_value = 314
        w.contents = lambda: text
        w.async_call = lambda work, done: done(work())

        def select(project, task, *, history=False):
            w.generation += 1
            w.page, w.center, w.project, w.task = "task", False, project, task
            w.reading_history, w.center_return = history, None
            w.edit = wb.draft(self.store, project, task)
            w.files = w.edit["files"].copy()
            w.snapshot = ops.request(self.store, dict(mode="read", task=task))

        w.select = select
        row = Mock()
        row.translate_coordinates.return_value = (0, 400)
        row.get_height.return_value = 80
        w.overview = Mock()
        w.center_rows = [(tuple(item[k] for k in ("projectID", "thread", "id", "run", "metadata")), row)]
        w.open_center_row(item, w.lookup)
        return w

    def test_return_scroll_waits_for_same_result_and_current_search(self):
        with self.store.tx() as db:
            self.turn(db, "first", "matched answer")
        hit, = self.page("matched")["hits"]
        for change in ("same", "insert", "reorder", "refresh", "refresh_insert", "run", "grant", "query", "late", "wheel"):
            with (
                self.subTest(change=change),
                patch.object(desktop, "zh", False, create=True),
                patch.object(desktop, "gtk", Mock(), create=True),
                patch.object(desktop, "clear"),
                patch.object(desktop, "box"),
                patch.object(desktop, "button") as button,
                patch.object(desktop, "label"),
            ):
                w = self.center_window(hit, "matched")
                w.page, w.center, w.center_return = "center", True, None
                w.filters, w.center_scope = [], None
                w.state["projects"][0]["name"] = "Lab"
                w.overview = w.row_actions = Mock()
                w.selection = Mock(scope=w.center_key[0], editing=False, key="")
                w.center_restore = Mock()
                w.center_restore.on_input = w.center_scrolled
                adj = w.overview_scroll.get_vadjustment()
                adj.get_value.return_value = 0
                row = dict(hit)
                entry = button.return_value
                entry.get_height.return_value = 80
                entry.translate_coordinates.return_value = (0, 400)
                if change.startswith("refresh"):
                    w.show_overview()
                    w.center_restore.reset_mock()
                    adj.get_value.return_value = 217
                    entry.translate_coordinates.return_value = (0, 200)
                elif change == "run":
                    row["run"] = uid()
                elif change == "grant":
                    row["projectID"] = self.second
                    w.state["projects"] = [dict(id=self.second, name="Lab")]
                elif change == "query":
                    w.center_find.get_text.return_value = "answer"
                    w.selection.scope = (None, False, "", "answer", "")
                w.async_call = Mock()
                w.show_overview()
                w.center_restore.schedule.assert_not_called()
                if change == "late":
                    w.cancel_lookup()
                if change == "wheel":
                    w.center_restore.on_input()
                rows = [row]
                expected = 217 if change.startswith("refresh") else 314
                if change in ("insert", "refresh_insert"):
                    rows.insert(0, dict(row, id=uid(), run=uid()))
                    expected += 80
                elif change == "reorder":
                    expected -= 160
                w.async_call.call_args.args[1](dict(hits=rows, following=None, skipped=False))
                if change in ("same", "refresh", "insert", "refresh_insert", "reorder"):
                    w.center_restore.schedule.assert_called_once()
                    view, current, value = w.center_restore.schedule.call_args.args
                    self.assertIs(view, w.overview_scroll)
                    # Layout of the rebuilt row becomes available only after rendering.
                    entry.translate_coordinates.return_value = (0, expected + (-17 if change.startswith("refresh") else 86))
                    self.assertEqual(value() if callable(value) else value, expected)
                    self.assertTrue(current())
                    w.cancel_lookup()
                    self.assertFalse(current())
                else:
                    w.center_restore.schedule.assert_not_called()

    def test_center_queue_advances_but_reading_or_editing_stays(self):
        with self.store.tx() as db:
            first = self.turn(db, "first", "matched answer")
        (item,) = self.state()
        follow = self.center_window(item)
        inspecting = self.center_window(item)
        inspecting.inspector_open = True
        inspecting.inspector.bound = object()
        editing = self.center_window(item, text="未发草稿")
        (hit,) = self.page("matched")["hits"]
        reading = self.center_window(hit, query="matched")
        reading.reader.show.assert_called_once()
        with self.store.tx() as db:
            second = self.turn(db, "queued", prior=first)
            self.turn(db, "unrelated", second=True)
        for w in (follow, editing, reading, inspecting):
            w.call = lambda **req: None
            detail = ops.request(self.store, dict(mode="read", task=first["id"]))
            w.async_call = lambda work, done: done((dict(w.state, tasks=self.state()), detail, None, True))
            w.refresh()
            self.assertTrue(w.center_return)
            self.assertEqual(w.project, self.grant)
            self.assertEqual(w.task, second["id"] if w is follow else first["id"])

        inspecting.inspector_open = False
        inspecting.refresh()
        self.assertEqual(inspecting.task, second["id"])
        self.assertTrue(inspecting.center_return)

    def test_center_draft_and_inspector_back_return_focus(self):
        with self.store.tx() as db:
            row = self.turn(db, "example")
        (item,) = self.state()
        w = self.center_window(item, text="carry")
        w.input.grab_focus.assert_called_once()
        w.body.get_visible.return_value = False  # Compact inspector covers the draft.
        w.close_inspector = Mock(side_effect=lambda: setattr(w, "inspector_open", False))
        w.inspector_open = True
        w.back_to_page()
        self.assertEqual(w.input.grab_focus.call_count, 2)
        self.assertEqual(w.task, row["id"])
        self.assertTrue(w.center_return)
        w.inspector_open = True
        w.input.get_editable.return_value = False
        w.back_to_page()
        self.assertEqual(w.input.grab_focus.call_count, 2)

    def test_same_task_message_hit_with_file_preview(self):
        self.check_message_hit_in_inspector("files")

    def test_same_task_message_hit_with_activity(self):
        self.check_message_hit_in_inspector("progress")

    def test_same_task_message_hit_with_changes(self):
        self.check_message_hit_in_inspector("changes")

    def check_message_hit_in_inspector(self, panel):
        with self.store.tx() as db:
            first = self.turn(db, "earlier", "before")
            self.turn(db, "later", "after", prior=first)
        earlier, = self.page("before")["hits"]
        hit, = self.global_page("after")["hits"]
        for compact in (False, True):
            for previous in (False, True):
                with self.subTest(compact=compact, previous=previous):
                    w = self.center_window(earlier if previous else self.state()[0], "before" if previous else "")
                    w.inspector_open, w.compact_detail = True, compact
                    if panel == "files":
                        w.task_files.owner, w.task_files.preedit = (w.project, w.task), False
                        w.task_files.project = w.project
                        w.task_files.permitted.return_value = {w.project: {}}
                    else:
                        w.inspector.bound = desktop.task_inspector.owner(w)
                        self.assertIsNotNone(w.inspector.bound)
                        w.inspector.changes = panel == "changes"
                    w.pending_return, w.home_selection = Mock(), None
                    w.earlier = Mock()
                    w.draft_values = Mock(return_value=w.edit)
                    reader = desktop.reading_panel.Reader.__new__(desktop.reading_panel.Reader)
                    w.reader, reader.w = reader, w
                    reader.origin = (w.project, w.task, w.generation) if previous else None
                    reader.layout, reader.entry = Mock(), Mock()
                    position, saved = w.center_position, w.edit.copy()
                    reader.show("after", hit["match"], center=hit)
                    self.assertEqual(reader.target, hit["match"])
                    reader.entry.grab_focus.assert_called_once()
                    self.assertEqual(w.inspector_open, not compact)
                    if compact:
                        w.task_files.reset.assert_called_once()
                        if previous:
                            w.body.set_visible.assert_called_once_with(True)
                    else:
                        w.task_files.reset.assert_not_called()
                        w.inspector.reset.assert_not_called()
                    self.assertTrue(w.center_return)
                    self.assertIs(w.center_position, position)
                    self.assertEqual(w.edit, saved)

    def test_activity_does_not_yield_to_stale_search_or_take_over_a_pending_review(self):
        with self.store.tx() as db:
            self.turn(db, "one", "matched")
        hit, = self.global_page("matched")["hits"]
        for reason in ("modal", "generation", "permission", "head"):
            with self.subTest(reason=reason):
                w = self.center_window(hit, "matched")
                w.compact_detail = w.inspector_open = True
                w.earlier, w.review = Mock(), Mock()
                w.inspector.bound = desktop.task_inspector.owner(w)
                w.inspector.allowed.return_value = reason != "modal"
                if reason == "generation":
                    w.generation += 1
                elif reason == "permission":
                    w.state["projects"].clear()
                reader = desktop.reading_panel.Reader.__new__(desktop.reading_panel.Reader)
                reader.w, reader.origin = w, (w.project, w.task, w.generation)
                reader.entry, reader.layout = Mock(), Mock()
                item = dict(hit, run=uid()) if reason == "head" else hit
                reader.show("matched", hit["match"], center=item)
                reader.entry.grab_focus.assert_not_called()
                w.inspector.reset.assert_not_called()
                w.body.set_visible.assert_not_called()
                w.review.assert_not_called()

    def test_file_preview_does_not_yield_to_late_search(self):
        with self.store.tx() as db:
            self.turn(db, "one", "matched")
        hit, = self.global_page("matched")["hits"]
        for reason in ("editing", "modal", "preedit", "owner", "permission", "head"):
            with self.subTest(reason=reason):
                w = self.center_window(hit, "matched")
                w.compact_detail = w.inspector_open = True
                w.earlier = Mock()
                w.inspector.allowed.return_value = reason != "modal"
                w.copy_guard = Mock() if reason == "editing" else None
                w.task_files.owner = (w.project, uid() if reason == "owner" else w.task)
                w.task_files.project, w.task_files.preedit = w.project, reason == "preedit"
                w.task_files.permitted.return_value = {} if reason == "permission" else {w.project: {}}
                reader = desktop.reading_panel.Reader.__new__(desktop.reading_panel.Reader)
                reader.w, reader.origin = w, (w.project, w.task, w.generation)
                reader.entry, reader.layout = Mock(), Mock()
                item = dict(hit, run=uid()) if reason == "head" else hit
                reader.show("matched", hit["match"], center=item)
                reader.entry.grab_focus.assert_not_called()
                w.task_files.reset.assert_not_called()
                w.body.set_visible.assert_not_called()
                if w.copy_guard:
                    w.copy_guard.assert_not_called()

    def test_center_attachment_alone_is_a_draft(self):
        with self.store.tx() as db:
            task = self.turn(db, "example", modelBinding=wb.models.current(db)["binding"])
            file = ops.read_attachment(ops.binding(self.store, db, self.grant), "read.txt")[0]
        (item,) = self.state()
        empty = self.center_window(item)
        empty.input.grab_focus.assert_not_called()
        saved = wb.draft(self.store, self.grant, task["id"], dict(empty.edit, files=[file]))
        w = self.center_window(item)
        self.assertEqual(w.edit, saved)
        self.assertEqual(w.files, [file])
        w.input.grab_focus.assert_called_once()
        self.assertEqual(wb.draft(self.store, self.grant, task["id"]), saved)

    def test_center_late_detail_does_not_take_new_focus(self):
        with self.store.tx() as db:
            self.turn(db, "first")
        (item,) = self.state()
        for reason in ("generation", "run", "draft", "focus", "inspector", "reader", "permission", "same"):
            with self.subTest(reason=reason):
                w = self.center_window(item, text="未发")
                w.input.grab_focus.reset_mock()
                w.draft_focus = (item, w.generation, w.edit["operationID"], w.win.get_focus())
                if reason == "generation":
                    w.generation += 1
                elif reason == "run":
                    w.snapshot["run"] = uid()
                elif reason == "draft":
                    w.edit["operationID"] = uid()
                elif reason == "focus":
                    w.win.get_focus.return_value = object()
                elif reason == "inspector":
                    w.inspector_open = True
                elif reason == "reader":
                    w.reader.origin = object()
                elif reason == "permission":
                    w.state["projects"].clear()
                w.restore_draft_focus()
                w.restore_draft_focus()
                self.assertEqual(w.input.grab_focus.call_count, int(reason == "same"))

    def test_archived_and_late_row_callbacks(self):
        w = desktop.Window.__new__(desktop.Window)
        w.closed = w.busy = False
        w.center = w.archived = True
        w.lookup = 2
        w.center_find = Mock()
        w.center_find.get_text.return_value = "blue"
        w.selection = SimpleNamespace(scope=(None, True, "", "blue", ""), editing=False, open=Mock())
        w.async_call = w.select = Mock()
        task = dict(id=uid(), archived=True)
        w.open_center_row(task, 2)
        w.async_call.assert_not_called()
        w.selection.editing = True
        w.open_center_row(task, 2)
        w.selection.open.assert_called_once_with(task, None)
        w.selection.editing = w.archived = task["archived"] = False
        w.open_center_row(task, 1)
        w.center_find.get_text.return_value = "late"
        w.open_center_row(task, 2)
        w.async_call.assert_not_called()


if __name__ == "__main__":
    unittest.main()
