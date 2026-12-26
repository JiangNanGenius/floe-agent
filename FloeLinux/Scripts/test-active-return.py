#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner-only cases for the GTK running task shortcut."""

from pathlib import Path
import runpy
from functools import cache
import socket
import threading
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
import active_return as ar
import desktop
import desktop_ops
import host
import tasks
import unsent_drafts
import workbench as wb
from store import encode, now, uid


class Return(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        self.server = host.Host.__new__(host.Host)
        self.server.store, self.server.worker = self.store, self.worker
        self.server.stop, self.server.temporary_epoch = threading.Event(), uid()
        self.w = NS(
            page="task",
            project=None,
            task=None,
            snapshot=None,
            generation=0,
            temp=None,
            composing=False,
            busy=False,
            closed=False,
            art=None,
            edit={"operationID": uid()},
            reader=NS(origin=None),
            inspector_open=False,
            compact_detail=False,
            selection=NS(editing=False, scope=None),
            flush=Mock(return_value=True),
            scope_available=desktop.Window.scope_available,
            root=self.store.root,
            _switch=Mock(),
            refresh=Mock(),
            header=Mock(),
        )
        self.nav = ar.Shortcut.__new__(ar.Shortcut)
        self.nav.button = Mock()
        self.nav.w, self.nav.menu, self.nav.request = self.w, None, None
        self.w.running = self.nav
        self.w.win = Mock()
        self.w.recovery = NS(menu=None)
        self.w.call = Mock(side_effect=self.state)
        def queue(work, finish):
            result = cache(work)
            self.deliver = lambda: finish(result())

        self.w.async_call = queue

    def state(self, action="desktop"):
        self.assertEqual(action, "desktop")
        left, right = socket.socketpair()
        with left, right:
            left.settimeout(2)
            left.sendall(encode(dict(action=action)))
            left.shutdown(socket.SHUT_WR)
            self.server.local_request(right, threading.Semaphore())
            return host.read_local(left)

    def add(self, kind="running", second=False, personal=False, claimed=True):
        with self.store.tx() as db:
            grant = self.second if second else self.grant
            project = db.execute("SELECT project FROM grants WHERE grantID=?", (grant,)).fetchone()[0]
            if personal:
                grant = project = "@ordinary"
            t = wb.queued_task(db, project, grant, "check", "agent", "model", personal)
            t["phase"] = kind
            if kind in ("question", "approval"):
                card = (
                    dict(pendingQuestion=dict(requestID=uid()))
                    if kind == "question"
                    else dict(pendingApproval=dict(callID=uid()))
                )
                t.update(phase="waiting", card=card, expires=now() + 240)
            tasks.save(db, t)
            if claimed:
                self.worker.claimed.add(t["id"])
            return t

    def rows(self):
        self.w.state = self.state()
        options = ar.candidates(self.w, self.w.state)
        self.nav.fingerprint = tuple(map(ar.identity, options))
        return options

    def change(self, t, **kw):
        t.update(kw)
        with self.store.tx() as db:
            tasks.save(db, t)

    def test_live_owner_priority_and_same_thread(self):
        self.add("running", claimed=False)
        self.add("queued", claimed=False)
        running = self.add()
        question = self.add("question", second=True)
        self.assertEqual([t["id"] for t in self.rows()], [question["id"], running["id"]])
        self.w.task = running["id"]
        self.assertEqual([t["id"] for t in self.rows()], [question["id"]])
        self.w.snapshot = dict(thread=running["id"])
        self.w.task = uid()
        self.assertEqual(len(self.rows()), 1)
        for page in ("files", "tools", "center", "creative"):
            self.w.page = page
            self.assertEqual(len(self.rows()), 2)
        self.w.temp = True
        self.assertEqual(self.rows(), [])
        self.w.temp = False
        self.server.stop.set()
        self.assertEqual(self.rows(), [])

    def test_personal_and_stream_progress(self):
        item = self.add(personal=True)
        (row,) = self.rows()
        self.nav.go(row)
        self.nav.go(row)
        self.change(item, output="delta")
        self.deliver()
        self.deliver()
        self.w._switch.assert_called_once_with(None, item["id"], True)
        self.w.call.assert_called_once_with(action="desktop")
        self.assertEqual(self.home, wb.draft(self.store, None, None))

    def test_recovery_menu_supersedes_inflight_return_even_after_dismiss(self):
        w = self.w
        self.add("question")
        (row,) = self.rows()
        w.edit = unsent_drafts.exchange(self.store, None, self.home, None)
        w.draft_values = lambda: w.edit.copy()
        w.goals = NS(creating=False)
        w.input = Mock()
        ui = Mock()
        ui.gtk.Window.list_toplevels.return_value = []
        w.recovery = unsent_drafts.Recovery(w, ui)
        w.recovery.sync()
        self.nav.go(row)
        w.recovery.open()
        self.assertIsNotNone(w.recovery.menu)
        w.recovery.cancel()
        self.deliver()
        w._switch.assert_not_called()
        self.assertEqual(len(unsent_drafts.dates(w.root, None)), 1)
        self.assertEqual(wb.draft(self.store, None, None), w.edit)

    def test_return_detaches_focus_from_disappearing_trigger(self):
        self.add()
        (row,) = self.rows()
        self.w.win.get_focus.return_value = self.nav.button
        self.nav.go(row)
        self.deliver()
        self.w.win.set_focus.assert_called_once_with(None)
        self.w._switch.assert_called_once_with(row["projectID"], row["id"], True)

    def test_return_yields_to_current_page_search(self):
        self.add("question")
        (row,) = self.rows()
        w = self.w
        for page in ("center", "files", "tools", "creative"):
            with self.subTest(page=page):
                w.page = page
                w._switch.reset_mock()
                w.flush.reset_mock()
                w.win.get_focus.return_value = self.nav.button
                self.nav.go(row)
                self.assertIsNotNone(self.nav.request)
                w.win.get_focus.return_value = object()
                self.deliver()
                self.assertIsNone(self.nav.request)
                w._switch.assert_not_called()
                w.flush.assert_not_called()

    def test_return_yields_to_new_center_scope(self):
        self.add("approval")
        (row,) = self.rows()
        w = self.w
        w.page = "center"
        w.selection.scope = (self.grant, False, "", "", "")
        self.nav.go(row)
        w.selection.scope = (self.second, False, "", "", "")
        self.deliver()
        w._switch.assert_not_called()
        w.flush.assert_not_called()
        self.nav.go(row)
        # Refreshing the same filter must not cancel a deliberate retry.
        w.selection.scope = tuple(list(w.selection.scope))
        self.deliver()
        w._switch.assert_called_once_with(self.grant, row["id"], True)

    def test_return_respects_new_focus(self):
        self.add()
        (row,) = self.rows()
        self.nav.go(row)
        self.w.win.get_focus.return_value = object()
        self.deliver()
        self.w._switch.assert_not_called()
        self.w.flush.assert_not_called()

    def test_return_focus_only_for_the_selected_draft(self):
        self.add()
        (row,) = self.rows()
        # Use the real window's focus guards with a synthetic GTK input.
        w = desktop.Window.__new__(desktop.Window)
        vars(w).update(vars(self.w))
        self.nav.w = w
        w.input, w.inspector, w.body = Mock(), Mock(), Mock()
        w.files = []
        before = wb.draft(self.store, self.grant, row["id"])
        original = wb.draft(self.store, self.grant, row["id"], dict(before, content="未发送", cursor=3, anchor=1))
        w.contents = lambda: w.edit["content"]
        w.center_return = None

        def switch(project, task, history):
            w.project, w.task, w.snapshot = project, task, dict(row)
            w.generation += 1
            w.edit = wb.draft(self.store, project, task)
            w.reading_history = history

        w._switch = switch
        self.nav.go(row)
        self.deliver()
        self.assertEqual(w.task, row["id"])
        w.input.grab_focus.assert_called_once()
        self.assertFalse(w.center_return)
        self.assertEqual(w.edit, original)
        self.assertEqual(wb.draft(self.store, w.project, w.task), original)

    def live_return_window(self, row):
        w = desktop.Window.__new__(desktop.Window)
        vars(w).update(vars(self.w))
        self.nav.w = w
        del w._switch, w.refresh
        w.loading = False
        w.files = []
        w.expanded = set()
        w.selection.reset = Mock()
        w.recovery.sync = Mock()
        w.earlier = NS(origin=None, review=lambda: None)
        for name in ("win", "input", "body", "inspector", "library", "sidebar", "pages",
                     "space_files", "task_files", "plan_actions", "goals", "close_inspector", "remember"):
            setattr(w, name, Mock())
        w.contents = lambda: w.edit["content"]
        w.render = w.restore_draft_focus
        w.load_draft = lambda **kw: setattr(w, "edit", wb.draft(self.store, w.project, w.task))
        calls = []

        def delay(job, done):
            if w.task is None:
                done(self.state())
            else:
                calls.append(done)

        w.async_call = delay
        self.nav.go(row)
        self.assertEqual(w.task, row["id"])

        def deliver():
            if not calls:
                w.refresh()
            with self.store.tx() as db:
                detail = desktop_ops.details(self.store, db, wb.get_task(self.store, db, w.task))
            calls.pop(0)((self.state(), detail, None, True))

        return w, deliver

    def advance_queue(self, first):
        with self.store.tx() as db:
            second = wb.queued_task(db, first["project"], first["grant"], "queued", "agent", "model", False)
            second.update(previousTask=first["id"], thread=first["id"], phase="running")
            first["nextTask"] = second["id"]
            tasks.finish(db, first, "completed")
            tasks.save(db, second)
        self.worker.claimed.add(second["id"])
        return second

    def test_active_return_follows_queue_only_after_open(self):
        first = self.add()
        (row,) = self.rows()
        w, deliver = self.live_return_window(row)
        deliver()
        self.assertEqual(w.snapshot["run"], first["run"])
        w.input.grab_focus.assert_not_called()
        second = self.advance_queue(first)
        w.inspector_open, w.inspector.bound = True, object()
        deliver()
        self.assertEqual(w.task, first["id"])
        w.inspector_open = False
        w.edit["content"] = "not sent"
        deliver()
        self.assertEqual(w.task, first["id"])
        w.edit["content"] = ""
        w.files = [object()]
        deliver()
        self.assertEqual(w.task, first["id"])
        w.files = []
        deliver()
        self.assertEqual(w.task, second["id"])

    def test_active_return_waiting_card_follows_after_matching_arrival(self):
        first = self.add("question")
        (row,) = self.rows()
        w, deliver = self.live_return_window(row)
        deliver()
        self.assertEqual(w.snapshot["pendingID"], row["activeHere"])
        self.assertFalse(w.reading_history)
        second = self.advance_queue(first)
        w.reader.origin = object()
        deliver()
        self.assertEqual(w.task, first["id"])
        w.reader.origin = None
        deliver()
        self.assertEqual(w.task, second["id"])

    def test_active_return_changed_request_stays_at_original_turn(self):
        first = self.add("question")
        (row,) = self.rows()
        w, deliver = self.live_return_window(row)
        first["card"]["pendingQuestion"]["requestID"] = uid()
        self.change(first)
        deliver()
        self.advance_queue(first)
        deliver()
        self.assertEqual(w.task, first["id"])

    def test_active_return_does_not_redirect_before_first_snapshot(self):
        first = self.add()
        (row,) = self.rows()
        w, deliver = self.live_return_window(row)
        self.advance_queue(first)
        deliver()
        deliver()
        self.assertEqual(w.task, first["id"])

    def test_narrow_return_identifies_other_task_without_opening_it(self):
        t = self.add("approval", second=True)
        w = self.w
        w.state = self.state()
        w.task, w.project = uid(), self.grant
        w.layout_key = (510,)
        w.project_name = lambda p: "Lab · Beta" if p["id"] == self.second else "Lab · Alpha"
        ui = Mock()
        ui.tr.side_effect = lambda en, zh: en
        nav = ar.Shortcut(w, ui)
        nav.sync()
        detail = nav.button.set_tooltip_text.call_args.args[0]
        self.assertIn("Approval", detail)
        self.assertIn("Lab · Beta", detail)
        self.assertIn(t["prompt"], detail)
        self.assertNotIn("Alpha", detail)
        ui.label.assert_not_called()
        self.assertIn("Approval", nav.button.update_property.call_args.args[1][-1])
        w._switch.assert_not_called()
        w.layout_key = (920,)
        nav.sync()
        ui.label.assert_called_once_with("Approval", "small")
        self.worker.claimed.clear()
        w.state = self.state()
        nav.sync()
        nav.button.set_visible.assert_called_with(False)

    def legacy_action(self):
        w = desktop.Window.__new__(desktop.Window)
        vars(w).update(vars(self.w))
        w.state = self.state()
        self.nav.w = w
        ui = Mock()
        ui.gtk.Window.list_toplevels.return_value = []
        w.recovery = unsent_drafts.Recovery(w, ui)
        w.goals = NS(creating=False)
        w.mode, w.files, w.pending_save = "enqueue", [], None
        for name in ("input", "task_files", "attach", "strategy", "chips", "upcoming", "banner",
                     "load_draft", "render"):
            setattr(w, name, Mock())
        w.contents = lambda: ""
        wb.draft(self.store, None, None, dict(self.home, content="", cursor=0, anchor=0))
        with self.store.tx() as db:
            for grant, text in ((self.grant, "first"), (self.second, "second")):
                wb._put(db, grant, "", dict(content=text, cursor=3, anchor=1, files=[]))
        w.project = self.grant
        w.edit = wb.draft(self.store, w.project, None)
        self.enterContext(patch.object(desktop, "zh", False, create=True))
        with (patch.object(desktop, "clear"),
              patch.object(desktop.draft_attachment, "menu"), patch.object(desktop, "button") as button):
            w.controls(dict(files=True), False)
            return w, button.call_args.args[1]

    def test_legacy_action_cannot_restore_another_project(self):
        w, restore = self.legacy_action()
        w.generation += 1
        w.project = self.second
        w.edit = wb.draft(self.store, w.project, None)
        restore()
        self.assertEqual(wb.draft(self.store, self.second, None), w.edit)
        w.input.grab_focus.assert_not_called()

    def test_legacy_restore_excludes_composition_menu_and_late_return(self):
        self.add("question")
        (row,) = self.rows()
        w, restore = self.legacy_action()
        with patch.object(w, "composing", True):
            restore()
        self.assertEqual(wb.draft(self.store, self.grant, None), w.edit)
        with patch.object(w.recovery, "menu", object()):
            restore()
        self.assertEqual(wb.draft(self.store, self.grant, None), w.edit)
        self.nav.go(row)
        restore()
        self.deliver()
        w._switch.assert_not_called()
        saved = wb.draft(self.store, self.grant, None)
        self.assertEqual((saved["content"], saved["cursor"], saved["anchor"]), ("first", 3, 1))
        self.assertIsNone(saved["legacy"])
        w.input.grab_focus.assert_called_once()

    def test_legacy_restore_refuses_changed_revision_during_flush(self):
        w, restore = self.legacy_action()

        def change(**kwargs):
            with self.store.tx() as db:
                wb._put(db, self.grant, "", dict(content="changed", cursor=3, anchor=1, files=[]))
            w.edit = wb.draft(self.store, self.grant, None)
            return True

        w.flush = change
        restore()
        self.assertEqual(wb.draft(self.store, self.grant, None), w.edit)
        self.assertTrue(w.edit["legacy"])
        w.input.grab_focus.assert_not_called()

    def test_legacy_restore_preserves_current_text_or_attachment(self):
        w, restore = self.legacy_action()
        with patch.object(w, "contents", return_value="new"):
            restore()
        with patch.object(w, "files", [dict(path="read.txt")]):
            restore()
        self.assertEqual(wb.draft(self.store, self.grant, None), w.edit)
        w.input.grab_focus.assert_not_called()

    def test_late_and_stale(self):
        t = self.add()
        (row,) = self.rows()
        for change in (
            dict(page="tools"),
            dict(generation=2),
            dict(busy=True),
            dict(temp=True),
            dict(composing=True),
            dict(edit=dict(operationID=uid())),
        ):
            old = {k: getattr(self.w, k) for k in change}
            self.nav.go(row)
            vars(self.w).update(change)
            self.deliver()
            self.w._switch.assert_not_called()
            vars(self.w).update(old)
        self.nav.go(row)
        self.nav.cancel()
        self.deliver()
        self.w._switch.assert_not_called()
        self.nav.go(row)
        self.change(t, run=uid())
        self.deliver()
        self.w._switch.assert_not_called()
        self.assertFalse(ar.valid(self.store.root, row))

    def test_withdrawn_claim_ended_or_cancelled(self):
        t = self.add()
        (row,) = self.rows()
        self.nav.go(row)
        self.worker.claimed.clear()
        self.deliver()
        self.w._switch.assert_not_called()
        self.worker.claimed.add(t["id"])
        for state in ("cancelling", "cancelled", "completed", "interrupted", "failed"):
            self.change(t, phase=state)
            self.assertEqual(self.rows(), [])
            self.assertFalse(ar.valid(self.store.root, row))

    def test_card_identity_and_revoke_between_reply_and_navigation(self):
        t = self.add("approval")
        (row,) = self.rows()
        self.nav.go(row)
        self.change(t, card=dict(pendingApproval=dict(callID=uid())))
        self.deliver()
        self.w._switch.assert_not_called()
        (new,) = self.rows()
        self.w.call = Mock(return_value=self.w.state)
        self.nav.go(new)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.deliver()
        self.w._switch.assert_not_called()
        self.assertEqual(self.rows(), [])

    def test_expired_card_replaced_folder_and_followup(self):
        t = self.add("question")
        (row,) = self.rows()
        self.change(t, expires=now() - 1)
        self.assertFalse(ar.valid(self.store.root, row))
        self.assertEqual(self.rows(), [])
        self.change(t, expires=now() + 10, nextTask=uid())
        self.assertEqual(self.rows(), [])
        self.assertFalse(ar.valid(self.store.root, row))
        del t["nextTask"]
        self.change(t)
        self.root.rename(self.base / "original")
        self.root.mkdir()
        self.assertFalse(ar.valid(self.store.root, row))
        self.assertEqual(self.rows(), [])

    def test_unsaved_or_blocked_navigation(self):
        self.add("approval")
        (row,) = self.rows()
        self.w.flush.return_value = False
        self.nav.go(row)
        self.deliver()
        self.w._switch.assert_not_called()
        self.w.flush.return_value = True
        self.w.page = "creative"
        self.w.art = NS(pending=True)
        self.nav.go(row)
        self.assertIsNone(self.nav.request)
        self.w.page = "center"
        self.w.selection.editing = True
        self.nav.go(row)
        self.assertIsNone(self.nav.request)
        self.w.selection.editing = False
        self.nav.go(row)
        self.deliver()
        self.w._switch.assert_called_once_with(self.grant, row["id"], True)


if __name__ == "__main__":
    unittest.main()
