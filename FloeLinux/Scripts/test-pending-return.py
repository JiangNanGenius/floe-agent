#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Owner socket and synthetic waiting runs. No display or credentials required."""

from pathlib import Path
import runpy
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-active-return.py")))
import active_return as ar
import desktop
import desktop_ops
import local_reading
import workbench as wb
from store import now, uid


class Pending(unittest.TestCase):
    add = base["Return"].add
    change = base["Return"].change
    state = base["Return"].state

    def setUp(self):
        base["Return"].setUp(self)
        w = self.w
        w.inspector_open = w.compact_detail = True
        w.earlier = NS(origin=None)
        w.layout_key = None
        w.inspector = NS(allowed=Mock(return_value=True))
        w.review = Mock()
        self.slot = Mock()
        self.slot.get_first_child.return_value = None
        self.slot.append.side_effect = lambda b: setattr(self.slot.get_first_child, "return_value", b)

        def button(caption, run, icon, style, only):
            return NS(title=caption, click=run, icon_only=only, get_mapped=lambda: True)

        ui = NS(box=lambda **kw: self.slot, button=button, tr=lambda en, zh: en,
                clear=lambda s: setattr(s.get_first_child, "return_value", None))
        self.pending = ar.Pending(w, ui)

    def show(self, t):
        w = self.w
        w.state = self.state()
        w.task, w.project = t["id"], None if t["grant"] == "@ordinary" else t["grant"]
        row = next(r for r in w.state["tasks"] if r["id"] == w.task)
        w.snapshot = dict(row, pendingID=row.get("activeHere"))
        self.pending.sync()
        return self.slot.get_first_child()

    def test_active_exact_card_only(self):
        for kind, personal in (("question", True), ("approval", False)):
            t = self.add(kind, personal=personal)
            b = self.show(t)
            self.assertEqual(b.title, kind.title())
            b.click()
            b.click()
            self.w.review.assert_called_once()
            check = self.w.review.call_args.args[0]
            self.assertTrue(check(self.state()))
            self.assertFalse(check(self.state()))
            self.w.review.reset_mock()
            self.assertNotIn(t["id"], [r["id"] for r in ar.candidates(self.w, self.state())])
        self.w.flush.assert_not_called()
        self.w._switch.assert_not_called()

    def test_unclaimed_stopping_and_other_task(self):
        self.add("question", second=True)
        for t in (self.add("running"), self.add("question", claimed=False),
                  self.add("approval", personal=False)):
            if t["id"] in self.worker.claimed and t["phase"] == "waiting":
                self.change(t, stop=True)
            self.assertIsNone(self.show(t))

    def test_withdrawn_or_changed_after_read(self):
        for change in (dict(expires=now() - 1), dict(run=uid()), dict(phase="cancelled"),
                       dict(nextTask=uid()), dict(card=dict(pendingQuestion=dict(requestID=uid())))):
            t = self.add("question")
            self.show(t).click()
            reply = self.state()
            self.change(t, **change)
            self.assertFalse(self.w.review.call_args.args[0](reply))
        self.show(self.add("approval")).click()
        reply = self.state()
        self.root.rename(self.base / "removed")
        self.root.mkdir()
        self.assertFalse(self.w.review.call_args.args[0](reply))

    def test_claim_and_permission(self):
        t = self.add("approval")
        b = self.show(t)
        b.click()
        self.worker.claimed.clear()
        self.assertFalse(self.w.review.call_args.args[0](self.state()))
        self.worker.claimed.add(t["id"])
        b.click()
        reply = self.state()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.assertFalse(self.w.review.call_args.args[0](reply))

    def test_layout_and_old_button(self):
        w = self.w
        b = self.show(self.add("question"))
        w.inspector.allowed.return_value = False
        b.click()
        w.review.assert_not_called()
        w.inspector.allowed.return_value = True
        b.click()
        check = w.review.call_args.args[0]
        self.pending.clear()
        self.pending.sync()
        b.click()
        w.review.assert_called_once()
        self.assertFalse(check(self.state()))
        w.compact_detail = False
        w.feed, w.actions = Mock(), Mock()
        w.feed.get_height.return_value = 200
        bounds = Mock()
        bounds.get_height.return_value = 40
        w.actions.compute_bounds.return_value = True, bounds
        for pos, hidden in [(160, False), (161, True), (-3, True), (0, False)]:
            bounds.get_y.return_value = pos
            self.pending.sync()
            self.assertEqual(bool(self.pending.key), hidden)

    def test_center_hit_keeps_exact_pending_request(self):
        w = self.w
        w.inspector_open = w.compact_detail = False
        w.feed, w.actions = Mock(), Mock()
        w.feed.get_mapped.return_value = False
        for kind, card in (("question", "pendingQuestion"), ("approval", "pendingApproval")):
            t = self.add(kind)
            self.change(t, prompt=kind, threadTitle=kind)
            page = local_reading.center_page(w.root, {self.grant: "Lab"}, False,
                                             "pending", kind, None, lambda: True)
            hit, = page["hits"]
            self.assertEqual((hit["title"], hit["pending"], hit["match"]), (kind, kind, t["id"]))
            w.reader.origin = (self.grant, t["id"], w.generation)
            button = self.show(t)
            self.assertEqual(button.title, kind.title())
            button.click()
            self.assertTrue(w.review.call_args.args[0](self.state()))
            button.click()
            w.reader.origin = None
            self.assertFalse(w.review.call_args.args[0](self.state()))
            w.earlier.origin = (self.grant, t["id"], t["run"])
            self.pending.sync()
            w.review.reset_mock()
            button.click()
            w.review.assert_not_called()
            self.slot.get_first_child().click()
            reply = self.state()
            self.change(t, card={card: {"requestID" if kind == "question" else "callID": uid()}})
            self.assertFalse(w.review.call_args.args[0](reply))
            w.earlier.origin = None
        w.flush.assert_not_called()
        w._switch.assert_not_called()

    def test_compact_pending_keeps_name_and_invalidates_wide_button(self):
        self.w.layout_key = (660,)
        wide = self.show(self.add("approval"))
        self.assertFalse(wide.icon_only)
        self.w.layout_key = (659,)
        self.pending.sync()
        compact = self.slot.get_first_child()
        self.assertTrue(compact.icon_only)
        self.assertEqual(compact.title, wide.title)
        wide.click()
        self.w.review.assert_not_called()
        compact.click()
        self.assertTrue(self.w.review.call_args.args[0](self.state()))

    def test_title_hit_only_offers_shortcut_outside_viewport(self):
        w = self.w
        w.inspector_open = w.compact_detail = False
        w.feed, w.actions = Mock(), Mock()
        w.feed.get_height.return_value = 300
        bounds = Mock()
        bounds.get_height.return_value = 40
        bounds.get_y.return_value = 310
        w.actions.compute_bounds.return_value = True, bounds
        button = self.show(self.add("question"))
        button.click()
        bounds.get_y.return_value = 260
        self.assertFalse(w.review.call_args.args[0](self.state()))
        self.pending.sync()
        self.assertIsNone(self.slot.get_first_child())
        button.click()
        w.review.assert_called_once()

    def test_late_modal_and_navigation(self):
        w = self.w
        t = self.add("question")
        for k, v in (("closed", True), ("page", "files"), ("generation", 12), ("task", uid()),
                     ("project", self.second), ("inspector_open", False), ("temp", object())):
            self.show(t).click()
            old = getattr(w, k)
            setattr(w, k, v)
            self.assertFalse(w.review.call_args.args[0](w.state), k)
            setattr(w, k, old)

    def test_real_review_read_does_not_resolve(self):
        w = self.w
        self.show(self.add("question"))
        w.modal = Mock()
        w.call = Mock(side_effect=[{"task": w.task}, w.state])
        desktop.Window.review(w, lambda state: False)
        self.deliver()
        self.assertEqual([c.kwargs["action"] for c in w.call.call_args_list], ["pending", "desktop"])
        w.modal.assert_not_called()



class Question(unittest.TestCase):
    """Run the real review handler with delayed local replies, without a display."""

    add = base["Return"].add
    change = base["Return"].change
    state = base["Return"].state

    def setUp(self):
        base["Return"].setUp(self)
        task = self.task = self.add("question")
        question = task["card"]["pendingQuestion"]
        self.item = dict(
            questionID=uid(), revision=1, text="Which days?", allowNote=True,
            selectionMode="multiple", answerSensitivity="ordinary",
            options=[dict(id=uid(), title=d) for d in ("Friday", "Monday")],
        )
        question.update(conversationID=task["id"], runID=task["run"], questions=[self.item])
        self.change(task)
        w = desktop.Window.__new__(desktop.Window)
        vars(w).update(vars(self.w))
        self.w = w
        w.state = self.state()
        w.task, w.project = task["id"], task["grant"]
        with self.store.tx() as db:
            w.snapshot = desktop_ops.details(self.store, db, task)
        w.edit = wb.draft(self.store, w.project, w.task)
        self.original = w.edit = wb.draft(self.store, w.project, w.task,
                                          dict(w.edit, content="original", cursor=4, anchor=1))
        self.waiting, self.dialogs, self.checks, self.entries = [], [], [], []
        w.inspector = NS(allowed=Mock(return_value=True))
        w.pending_return = ar.Pending(w, Mock())
        w.call = self.read
        w.async_call = lambda job, done: self.waiting.append((done, job()))
        w.center = False
        for name in ("running", "remember", "pages", "render", "sidebar", "plan_actions",
                     "actions", "banner", "selection"):
            setattr(w, name, Mock())
        self.scrollers = []
        w.modal = self.modal
        gtk = NS(CheckButton=lambda: self.control(self.checks), Entry=lambda **kw: self.control(self.entries))
        self.submit = Mock()
        for key, value in dict(gtk=gtk, zh=False, glib=Mock(), label=Mock(), box=Mock(),
                               button=self.submit).items():
            self.enterContext(patch.object(desktop, key, value, create=True))

    def read(self, **req):
        self.assertEqual(req["action"], "pending")
        with self.store.tx() as db:
            return wb.state(self.store, db, native=True, target=req["task"], project=req["project"])

    def scroller(self, *_):
        view = Mock()
        view.get_vadjustment().get_value.return_value = 0
        self.scrollers.append(view)
        return view

    def modal(self, *args, **kwargs):
        dialog, handlers = Mock(), {}
        dialog.get_child.return_value = self.scroller()
        dialog.get_visible.return_value = True
        dialog.connect.side_effect = lambda name, callback: handlers.update({name: callback})

        def close():
            if (dialog.get_visible() and "close-request" in handlers
                    and handlers["close-request"](dialog)):
                return
            dialog.get_visible.return_value = False

        dialog.close.side_effect = close
        self.dialogs.append(dialog)
        return dialog, Mock()

    @staticmethod
    def control(controls):
        widget = Mock()
        widget.get_active.return_value = False
        widget.get_text.return_value = ""
        widget.set_active.side_effect = lambda value: setattr(widget.get_active, "return_value", value)
        widget.set_text.side_effect = lambda value: setattr(widget.get_text, "return_value", value)
        controls.append(widget)
        return widget

    def finish(self):
        done, data = self.waiting.pop(0)
        done(data)

    def answer_later(self):
        self.w.review()
        self.finish()
        for check in self.checks:
            check.set_active(True)
        self.entries[-1].set_text("synthetic note")
        self.dialogs[-1].close()

    def tearDown(self):
        self.assertEqual(wb.draft(self.store, self.task["grant"], self.task["id"]), self.original)
        self.assertTrue(all(t["status"] == "waiting" for t in self.state()["tasks"]))

    def open_approval(self, before, after):
        approval = dict(toolName="files.edit", callID=uid(), workspaceName="Lab", path="read.txt",
                        reason="Review", previousText=before, text=after, canAllow=True)
        self.change(self.task, card=dict(pendingApproval=approval))
        self.w.state = self.state()
        with self.store.tx() as db:
            self.w.snapshot = desktop_ops.details(self.store, db, self.task)
        self.enterContext(patch.object(desktop, "gtk", Mock()))
        views = []
        desktop.gtk.TextView.side_effect = lambda **kwargs: views.append(Mock()) or views[-1]
        panes = self.enterContext(patch.object(desktop, "scroll", side_effect=self.scroller))
        self.w.review()
        self.finish()
        self.assertEqual([call.args[0] for call in panes.call_args_list], views)
        self.assertTrue(all(call.kwargs["editable"] is False
                            for call in desktop.gtk.TextView.call_args_list))
        buttons = {call.args[0]: call.args[1] for call in self.submit.call_args_list}
        self.assertTrue({"Deny", "Allow once"} <= buttons.keys())
        return views, buttons

    def reactivate(self, *, allowed=False):
        # Deliver Activate before the pending watcher has a chance to close this card.
        w, dialog = self.w, self.dialogs[-1]
        dialog.get_modal.return_value = True
        dialog.get_transient_for.return_value = w.win
        dialog.is_active.return_value = False
        for action in (dialog.present, dialog.unminimize, w.win.present, w.win.unminimize):
            action.reset_mock()
        window = NS(list_toplevels=lambda: [dialog])
        with patch.object(desktop.gtk, "Window", window, create=True):
            desktop._present_workbench(w.win)
        for action in (dialog.present, dialog.unminimize, w.win.unminimize):
            self.assertEqual(action.call_count, int(allowed))
        w.win.present.assert_not_called()
        dialog.close.assert_not_called()
        self.assertTrue(dialog.get_visible())
        self.assertIs(w.edit, self.original)
        w.flush.assert_not_called()
        w.refresh.assert_not_called()
        w.win.get_clipboard.assert_not_called()
        self.assertFalse(self.waiting)

    def test_activate_question_while_busy_then_expired(self):
        self.w.review()
        self.finish()
        self.entries[-1].set_text("unsubmitted")
        self.checks[0].set_active(True)
        with self.store.tx():
            self.reactivate()
        self.reactivate(allowed=True)
        self.change(self.task, expires=now() - 1)
        self.reactivate()
        self.assertEqual(self.entries[-1].get_text(), "unsubmitted")
        self.assertTrue(self.checks[0].get_active())

    def test_activate_question_after_switch_back_before_watch(self):
        w = self.w
        w.review()
        self.finish()
        original = w.project, w.task, w.snapshot
        other = self.add("question", second=True)
        w.generation += 1
        w.project, w.task, w.snapshot = other["grant"], other["id"], None
        self.reactivate()
        w.generation += 1
        w.project, w.task, w.snapshot = original
        self.reactivate()

    def test_activate_changed_approval_before_watch(self):
        self.open_approval("", "before")
        self.reactivate(allowed=True)
        self.task["card"]["pendingApproval"]["text"] = "after"
        self.change(self.task)
        self.reactivate()

    def test_activate_revoked_approval_before_watch(self):
        self.open_approval("", "draft")
        replacement = uid()
        with self.store.tx() as db:
            self.assertEqual(db.execute("UPDATE grants SET grantID=? WHERE grantID=?",
                                        (replacement, self.grant)).rowcount, 1)
        try:
            self.reactivate()
        finally:
            with self.store.tx() as db:
                self.assertEqual(db.execute("UPDATE grants SET grantID=? WHERE grantID=?",
                                            (self.grant, replacement)).rowcount, 1)

    def test_long_approval_copies_each_snapshot_without_resolving(self):
        before, after = "old line\n" * 100, "新" * 513
        views, actions = self.open_approval(before, after)
        clipboard = self.w.win.get_clipboard().set
        clipboard.assert_not_called()
        for view, title, value in zip(views, ("Copy original", "Copy new content"), (before, after), strict=True):
            view.get_buffer().set_text.assert_called_once_with(value)
            actions[title]()
            clipboard.assert_called_once_with(value)
            clipboard.reset_mock()
        self.assertFalse(self.waiting)

    def test_expired_approval_cannot_copy(self):
        _, actions = self.open_approval("old" * 200, "new" * 200)
        self.change(self.task, expires=now() - 1)
        actions["Copy original"]()
        self.assertFalse(self.dialogs[-1].get_visible())
        actions["Copy new content"]()
        self.w.win.get_clipboard().set.assert_not_called()

    def test_short_approval_stays_inline(self):
        views, actions = self.open_approval("", "new")
        self.assertFalse(views)
        self.assertFalse(any(title.startswith("Copy") for title in actions))

    def test_filtered_approval_is_readable_without_copy_shortcut(self):
        before = "<!doctype html>" + "a" * 600
        views, actions = self.open_approval(before, "normal")
        self.assertEqual(len(views), 1)
        views[0].get_buffer().set_text.assert_called_once_with(before)
        self.assertNotIn("Copy original", actions)

    def test_approval_scrolls_restore_independently_and_clamp(self):
        self.open_approval("original\n" * 150, "replacement\n" * 170)
        for view, value in zip(self.scrollers, (88, 1379, 2643), strict=True):
            view.get_vadjustment().get_value.return_value = value
        self.dialogs[-1].close()
        self.assertNotIn("replacement", repr(self.w.pending_return.positions))
        self.w.generation += 2
        self.w.review()
        self.finish()
        for view, value in zip(self.scrollers[3:], (88, 1379, 2000), strict=True):
            adj = view.get_vadjustment()
            adj.get_upper.return_value = 2200
            adj.get_page_size.return_value = 200
            tick, = view.add_tick_callback.call_args.args
            for _ in range(6):
                if not tick(view, None):
                    break
            adj.set_value.assert_called_once_with(value)
        self.assertFalse(self.waiting)

    def test_approval_change_with_same_id_starts_at_top(self):
        self.open_approval("old\n" * 170, "replacement\n" * 170)
        self.scrollers[-1].get_vadjustment().get_value.return_value = 155
        self.dialogs[-1].close()
        self.task["card"]["pendingApproval"]["text"] += "updated"
        self.change(self.task)
        self.w.review()
        self.finish()
        self.assertFalse(self.w.pending_return.positions)
        for pane in self.scrollers[3:]:
            pane.add_tick_callback.assert_not_called()

    def test_approval_expiration_drops_scroll(self):
        self.open_approval("old\n" * 170, "replacement\n" * 170)
        self.scrollers[-1].get_vadjustment().get_value.return_value = 155
        self.dialogs[-1].close()
        self.assertTrue(self.w.pending_return.positions)
        self.change(self.task, expires=now() - 1)
        self.w.state = self.state()
        self.w.pending_return.prune()
        self.assertFalse(self.w.pending_return.positions)

    def test_question_no_answer_and_changed_revision(self):
        self.item["text"] = "Schedule\n" * 100
        self.change(self.task)
        self.w.review()
        self.finish()
        self.scrollers[-1].get_vadjustment().get_value.return_value = 417
        self.dialogs[-1].close()
        self.assertFalse(self.w.pending_return.drafts)
        self.assertTrue(self.w.pending_return.positions)
        self.item["revision"] += 1
        self.change(self.task)
        self.w.review()
        self.finish()
        self.scrollers[-1].add_tick_callback.assert_not_called()
        self.assertFalse(self.w.pending_return.positions)

    def test_same_question(self):
        self.answer_later()
        self.w.review()
        self.finish()
        self.assertTrue(all(c.get_active() for c in self.checks[-2:]))
        self.assertEqual(self.entries[-1].get_text(), "synthetic note")

    def reopen_answer(self, start, end, *, focused=True):
        from library_panel import Library

        self.w.library = Library
        self.w.review()
        self.finish()
        entry = self.entries[-1]
        if self.checks:
            self.checks[0].set_active(True)
        entry.set_text("周五 Friday")
        field = entry.get_delegate()
        field.get_text.side_effect = entry.get_text
        field.get_property.return_value = start
        field.get_position.return_value = end
        self.dialogs[-1].get_focus.return_value = field if focused else self.checks[0]
        self.dialogs[-1].close()
        self.w.review()
        self.finish()
        restored = self.entries[-1]
        self.assertEqual(restored.get_text(), "周五 Friday")
        if self.checks:
            self.assertTrue(self.checks[-2].get_active())
        return restored

    def test_resume_note_selection(self):
        restored = self.reopen_answer(4, 1)
        restored.grab_focus.assert_called_once()
        restored.get_delegate().select_region.assert_called_once_with(4, 1)

    def test_resume_free_answer_caret(self):
        self.item.update(options=[], allowsFreeText=True)
        self.change(self.task)
        restored = self.reopen_answer(2, 2)
        restored.grab_focus.assert_called_once()
        restored.get_delegate().select_region.assert_called_once_with(2, 2)

    def test_note_does_not_take_focus_after_return_to_options(self):
        restored = self.reopen_answer(1, 4, focused=False)
        restored.grab_focus.assert_not_called()
        restored.get_delegate().select_region.assert_not_called()

    def test_free_text_and_sensitive(self):
        self.item["options"] = []
        self.change(self.task)
        self.answer_later()
        self.w.review()
        self.finish()
        self.assertEqual(self.entries[-1].get_text(), "synthetic note")
        self.item["answerSensitivity"] = "sensitive"
        self.change(self.task)
        self.dialogs[-1].close()
        self.answer_later()
        self.assertFalse(self.w.pending_return.drafts)

    def test_question_revision_changed(self):
        self.answer_later()
        self.item["revision"] += 1
        self.change(self.task)
        self.w.review()
        self.finish()
        self.assertFalse(any(c.get_active() for c in self.checks[-2:]))
        self.assertFalse(self.entries[-1].get_text())

    def test_late_after_center(self):
        self.w.review()
        self.w.navigate("center")
        self.w.page = "task"
        self.finish()
        self.assertFalse(self.dialogs)

    def test_focus_moved(self):
        self.w.review()
        self.w.win.get_focus.return_value = object()
        self.finish()
        self.assertFalse(self.dialogs)

    def test_expired_before_open(self):
        self.w.review()
        self.change(self.task, expires=now() - 1)
        self.finish()
        self.assertFalse(self.dialogs)

    def test_expired_before_submit(self):
        self.w.review()
        self.finish()
        self.checks[0].set_active(True)
        self.change(self.task, expires=now() - 1)
        self.submit.call_args.args[1]()
        self.assertFalse(self.dialogs[-1].get_visible())
        self.assertFalse(self.w.pending_return.drafts)

    def test_ended_request_drops_answer(self):
        self.answer_later()
        self.assertTrue(self.w.pending_return.drafts)
        self.change(self.task, expires=now() - 1)
        self.w.state = self.state()
        self.w.pending_return.prune()
        self.assertFalse(self.w.pending_return.drafts)

    def test_switch_same_title_and_back(self):
        self.answer_later()
        w = self.w
        original = w.snapshot
        other = self.add("question", second=True)
        other["card"]["pendingQuestion"]["questions"] = [self.item]
        self.change(other)
        with self.store.tx() as db:
            w.snapshot = desktop_ops.details(self.store, db, other)
        w.state = self.state()
        w.generation += 1
        w.task, w.project = other["id"], other["grant"]
        w.review()
        self.finish()
        self.assertEqual(len(self.dialogs), 2)
        self.assertFalse(any(c.get_active() for c in self.checks[-2:]))
        self.assertEqual(self.entries[-1].get_text(), "")
        self.dialogs[-1].close()
        w.task, w.project, w.snapshot = self.task["id"], self.task["grant"], original
        w.generation += 1
        w.review()
        self.finish()
        self.assertTrue(all(c.get_active() for c in self.checks[-2:]))
        self.assertEqual(self.entries[-1].get_text(), "synthetic note")

    def poll_later(self, result):
        poll = next(c.args[1] for c in desktop.glib.timeout_add.call_args_list if c.args[0] == 1000)
        with patch.object(self.w, "call", side_effect=[result]) as read:
            self.assertTrue(poll())
            read.assert_called_once_with(action="pending", task=self.w.task, project=self.w.project)
        deliver, response = self.waiting.pop()
        return lambda: deliver(response)

    def test_poll_timeout_keeps_live_question_and_late_failure_cannot_drop_closed_draft(self):
        self.w.flush.return_value = False
        self.w.review()
        self.finish()
        self.assertTrue(any(c.args and c.args[0] == "Closing the main window clears unsent answers."
                            for c in desktop.label.call_args_list))
        self.checks[0].set_active(True)
        self.entries[-1].set_text("不提交 Friday")
        late = self.poll_later(TimeoutError())
        self.poll_later(self.read(action="pending", task=self.w.task, project=self.w.project))()
        late()
        self.assertTrue(self.dialogs[-1].get_visible())
        self.assertTrue(self.checks[0].get_active())
        self.assertEqual(self.entries[-1].get_text(), "不提交 Friday")
        failure = self.poll_later({})
        self.dialogs[-1].close()
        self.assertTrue(self.w.pending_return.drafts)
        owner = self.w.project, self.w.task, self.w.snapshot
        other = self.add("question", second=True)
        self.w.state = self.state()
        self.w.project, self.w.task, self.w.snapshot = other["grant"], other["id"], None
        self.w.generation += 1
        self.w.pending_return.prune()
        failure()
        self.w.banner.set_text.assert_not_called()
        self.w.project, self.w.task, self.w.snapshot = owner
        self.w.generation += 1
        self.w.review()
        self.finish()
        self.assertTrue(self.checks[-2].get_active())
        self.assertEqual(self.entries[-1].get_text(), "不提交 Friday")
        self.w.flush.assert_not_called()
        self.assertFalse(self.waiting)

    def test_timeout_cannot_keep_an_expired_question(self):
        self.w.review()
        self.finish()
        self.entries[-1].set_text("Friday")
        old = self.poll_later(TimeoutError())
        self.change(self.task, expires=now() - 1)
        old()
        self.assertFalse(self.dialogs[-1].get_visible())
        self.assertFalse(self.w.pending_return.drafts)
        self.assertIn("wasn’t kept", self.w.banner.set_text.call_args.args[0])
        self.assertFalse(self.waiting)

    def test_unverified_close_does_not_claim_retention(self):
        self.w.review()
        self.finish()
        self.checks[0].set_active(True)
        self.entries[-1].set_text("not stored")
        with patch.object(ar, "valid", return_value=False):
            self.dialogs[-1].close()
        self.assertFalse(self.w.pending_return.drafts)
        self.w.banner.set_text.assert_called_once_with("Couldn’t verify the question. Your answer wasn’t kept.")
        self.assertFalse(self.waiting)

    def test_rejected_free_text_can_be_corrected_before_closing(self):
        self.item.update(options=[], allowsFreeText=True)
        self.change(self.task)
        self.w.review()
        self.finish()
        entry = self.entries[-1]
        entry.set_text("<html>synthetic</html>")
        self.dialogs[-1].close()
        self.assertTrue(self.dialogs[-1].get_visible())
        self.assertFalse(self.w.pending_return.drafts)
        self.assertEqual(self.submit.call_args.args[0], "Discard Answer and Close")
        stale = self.submit.call_args.args[1]
        entry.set_text("无提交")
        for c in entry.connect.call_args_list:
            if c.args[0] == "changed":
                c.args[1](entry)
        stale()
        self.assertTrue(self.dialogs[-1].get_visible())
        self.dialogs[-1].close()
        self.assertFalse(self.dialogs[-1].get_visible())
        self.w.review()
        self.finish()
        self.assertEqual(self.entries[-1].get_text(), "无提交")
        self.assertFalse(self.waiting)

    def test_closed_control_and_rejected_note(self):
        self.w.review()
        self.finish()
        choice = desktop.box.return_value
        choice.get_sensitive.return_value = True
        choice.set_sensitive.side_effect = lambda value: setattr(choice.get_sensitive, "return_value", value)
        submit = self.submit.call_args.args[1]
        self.checks[0].set_active(True)
        self.entries[-1].set_text("x" * 2049)
        self.dialogs[-1].close()
        self.assertTrue(self.dialogs[-1].get_visible())
        self.assertEqual(self.entries[-1].get_text(), "x" * 2049)
        self.assertFalse(self.w.pending_return.drafts)
        self.assertEqual(self.submit.call_args.args[0], "Discard Answer and Close")
        self.submit.call_args.args[1]()
        self.assertFalse(self.dialogs[-1].get_visible())
        submit()
        self.assertFalse(self.waiting)
        self.assertFalse(self.w.pending_return.drafts)

    def submit_question(self, *, free=False, note=False, accepted=False):
        choice = desktop.box.return_value
        choice.get_sensitive.return_value = True
        choice.set_sensitive.side_effect = lambda v: setattr(choice.get_sensitive, "return_value", v)
        self.item.update(options=[] if free else self.item["options"], allowNote=note,
                         selectionMode="multiple" if note else "single", allowsFreeText=free)
        self.change(self.task)
        self.w.review()
        self.finish()
        if not free:
            self.checks[0].set_active(True)
        if free or note:
            self.entries[-1].set_text("Friday morning")
        self.w.call = Mock(return_value={"receipt": True} if accepted else None)
        self.w.refresh = Mock()
        send = self.submit.call_args.args[1]
        send()
        send()
        self.w.call.assert_called_once()
        expected = "Friday morning" if free else dict(selected=["Friday"], note="Friday morning" if note else "")
        self.assertEqual(self.w.call.call_args.kwargs["answer"], expected)
        controls = self.checks + (self.entries if free or note else [])
        for control in controls:
            control.set_sensitive.assert_called_once_with(False)
        self.assertTrue(self.dialogs[-1].get_visible())
        return controls

    def test_free_text_locked_until_accepted(self):
        field, = self.submit_question(free=True, accepted=True)
        self.finish()
        self.assertFalse(self.dialogs[-1].get_visible())
        self.assertFalse(self.w.pending_return.drafts)
        field.set_sensitive.assert_called_once_with(False)

    def test_choice_and_note_reenabled_only_after_failure(self):
        controls = self.submit_question(note=True)
        self.finish()
        self.assertTrue(self.dialogs[-1].get_visible())
        for control in controls:
            control.set_sensitive.assert_called_with(True)
        self.assertTrue(self.checks[0].get_active())
        self.assertEqual(self.entries[-1].get_text(), "Friday morning")
        self.entries[-1].set_text("Monday morning")
        self.submit.call_args.args[1]()
        self.assertEqual(self.w.call.call_count, 2)
        self.assertEqual(self.w.call.call_args.kwargs["answer"]["note"], "Monday morning")
        self.finish()

    def test_expired_choice_stays_locked_on_failure(self):
        controls = self.submit_question()
        self.change(self.task, expires=now() - 1)
        self.finish()
        self.assertFalse(self.dialogs[-1].get_visible())
        for control in controls:
            control.set_sensitive.assert_called_once_with(False)

    def test_closed_question_stays_closed_on_late_failure(self):
        controls = self.submit_question(note=True)
        self.dialogs[-1].close()
        self.finish()
        self.assertFalse(self.dialogs[-1].get_visible())
        for control in controls:
            control.set_sensitive.assert_called_once_with(False)

    def test_double_open(self):
        self.w.review()
        self.w.review()
        while self.waiting:
            self.finish()
        self.assertEqual(len(self.dialogs), 1)


if __name__ == "__main__":
    unittest.main()
