#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exact schedule history through the real local scheduler, a manual clock and synthetic worker."""

import runpy
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-task-schedule.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import schedule_panel
import schedule_runs as runs
import task_schedule as sched
import tasks
import workbench
from store import Reject, uid, encode


class Runs(unittest.TestCase):
    fixture = base["Schedule"]
    for name in ("setUp", "native", "call", "start", "read", "run_one", "bind", "count",
                 "command", "post", "status", "tick"):
        locals()[name] = getattr(fixture, name)

    def scope(self):
        k = self.key
        return (self.store.root, (k["projectID"], k["task"], k["run"], k["thread"], 1),
                self.status()["revision"])

    def fire(self, n=1):
        self.post(self.command(hours=1))
        for index in range(n):
            if index:
                self.now += 3599
                self.clock = sched.Clock(lambda: self.now)
            self.tick(1 if index else 5)
            self.assertTrue(self.worker.next_task())
        source = self.scope()
        return source, runs.recent(*source)[0]

    def change(self, cid, **data):
        with self.store.tx() as db:
            t = workbench.get_task(self.store, db, cid)
            tasks.save(db, dict(t, **data))

    def test_repeated_same_prompt_exact_result_and_manual_follow(self):
        draft = workbench.draft(self.store, self.grant, self.t["id"])
        draft = workbench.draft(self.store, self.grant, self.t["id"],
                                dict(draft, content="keep", anchor=1, cursor=3))
        source, (new, old) = self.fire(2)
        self.assertEqual(new.due - old.due, 3600)
        self.change(old.task, output="first")
        self.change(new.task, output="second")
        with self.assertRaises(Reject):
            runs.recent(*source, old)
        manual = self.call("follow", task=new.task, run=new.run, text="next", operationID=uid())
        self.worker.next_task()
        self.bind(manual)
        source = self.scope()
        new, old = runs.recent(*source)[0]
        for item, answer in ((old, "first"), (new, "second"), (old, "first")):
            self.assertEqual(runs.recent(*source, item)[1], answer)
            self.assertTrue(runs.unchanged(*source, item))
        self.assertEqual(self.count(), 4)
        self.assertFalse(self.worker.next_task())
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), draft)

    def test_recent_bound_and_reopen(self):
        source, rows = self.fire(13)
        self.assertEqual(len(rows), 12)
        self.assertEqual(len(set(r.task for r in rows)), 12)
        self.assertEqual(rows[0].due, self.now)
        self.assertEqual(runs.recent(*source, rows[-1])[1], "agent reply")
        self.assertTrue(runs.unchanged(*source, rows[-1]))
        self.assertEqual(self.count(), 14)

    def test_skipped_unfinished_and_cancelled(self):
        self.post(self.command(hours=1))
        self.tick(5)
        self.now += 3599
        self.clock = sched.Clock(lambda: self.now)
        self.tick(1)
        source = self.scope()
        (item,) = runs.recent(*source)[0]
        self.assertEqual(item.phase, "queued")
        self.assertEqual(item.due, self.now - 3600)
        with self.assertRaises(Reject):
            runs.recent(*source, item)
        self.worker.recover()
        (interrupted,) = runs.recent(*source)[0]
        self.assertEqual(interrupted.phase, "interrupted")
        self.post(self.command("cancel"))
        self.assertFalse(runs.unchanged(*source, interrupted))
        self.assertEqual(runs.recent(*self.scope())[0], [interrupted])
        self.assertEqual(self.count(), 2)

    def test_inspector_schedule_origin_requires_this_turn(self):
        first = self.command()
        self.post(first)
        self.tick(5)
        self.assertTrue(self.worker.next_task())
        child = self.read(dict(id=self.read(self.t)["nextTask"]))
        due = schedule_panel.date(first["due"])
        plain = "Current schedule for this conversation"
        origin = "This schedule triggered this turn. Scheduled for " + due

        def inspect(turn, zh=False):
            self.bind(turn)
            w = Mock(root=self.store.root, page="task", closed=False, temp=None, snapshot=turn,
                     project=turn["projectID"], task=turn["id"], generation=7, state=dict(taskSchedules=True))
            w.modal.return_value = Mock(), Mock()
            w.scope_available.return_value = w.inspector.allowed.return_value = True
            w.call.side_effect = lambda **request: self.post(request)
            ui = Mock()
            ui.tr = lambda en, cn: cn if zh else en
            key = schedule_panel.task_inspector.owner(w)
            self.assertIsNotNone(key)
            schedule_panel.show(w, ui, key)
            w.async_call.assert_called_once()
            work, done = w.async_call.call_args.args
            reply = work()
            w.call.assert_called_once_with(**self.key, mode="list")

            def deliver():
                done(reply)
                w.async_call.assert_called_once()
                w.select.assert_not_called()
                w.send.assert_not_called()
                return [c.args[0] for c in ui.label.call_args_list if c.args]

            return deliver, ui

        with patch.object(sched, "dispatch") as dispatch, patch.object(self.worker, "next_task") as execute:
            labels = inspect(self.t)[0]()
            self.assertIn(plain, labels)
            self.assertNotIn(origin, labels)
            self.assertIn(origin, inspect(child)[0]())
            self.assertIn("本轮由此安排触发，原定时间为 " + due, inspect(child, True)[0]())
            with patch.object(runs, "recent", side_effect=Reject("conflict")):
                labels = inspect(child)[0]()
                self.assertIn(plain, labels)
                self.assertNotIn(origin, labels)
            late, stale_ui = inspect(child)
            # Same conversation and same instruction. The new plan has not fired.
            replacement = self.command(text=first["text"])
            self.assertNotEqual(first["operationID"], replacement["operationID"])
            self.post(replacement)
            before = self.status()
            self.assertNotIn(origin, late())
            stale_ui.label.return_value.set_text.assert_called_with("Unavailable or changed. Reopen to check.")
            fresh, ui = inspect(child)
            labels = fresh()
            self.assertIn(plain, labels)
            self.assertNotIn(origin, labels)
            self.assertIn("Pause", [c.args[0] for c in ui.button.call_args_list])
            self.assertEqual(self.status(), before)
            self.assertEqual(self.count(), 2)
            dispatch.assert_not_called()
            execute.assert_not_called()

    def test_personal_chat_and_replaced_schedule(self):
        t = self.native(action="compose", mode="start", projectID=None, ordinary=True, taskMode="chat",
                        operationID=uid(), files=[], text="example")
        self.worker.next_task()
        self.bind(t)
        source, (item,) = self.fire()
        self.assertEqual(runs.recent(*source, item)[1], "chat reply")
        self.bind(self.native(action="compose", mode="read", task=item.task, projectID=None))
        self.post(self.command("cancel"))
        newer, (other,) = self.fire()
        self.assertNotEqual(item.task, other.task)
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*newer, item)

    def test_damaged_receipt_no_fallback(self):
        source, (new, old) = self.fire(2)
        with self.store.tx() as db:
            db.execute("UPDATE local_ops SET receipt=? WHERE origin LIKE ?",
                       (encode(dict(task=new.task)), "schedule:%:" + str(old.due)))
        self.assertFalse(runs.unchanged(*source, old))
        with self.assertRaises(Reject):
            runs.recent(*source, old)

    def test_replaced_run(self):
        source, (_, old) = self.fire(2)
        self.change(old.task, run=uid())
        with self.assertRaises(Reject):
            runs.recent(*source)
        self.assertFalse(runs.unchanged(*source, old))

    def test_deleted_record(self):
        source, (_, old) = self.fire(2)
        with self.store.tx() as db:
            db.execute("DELETE FROM tasks WHERE id=?", (old.task,))
        self.assertFalse(runs.unchanged(*source, old))
        with self.assertRaises(Reject):
            runs.recent(*source, old)

    def test_archived(self):
        source, (item,) = self.fire()
        with self.store.tx() as db:
            db.execute("INSERT OR REPLACE INTO desktop_threads VALUES(?,?,NULL,0,1,?)",
                       (self.grant, self.t["id"], uid()))
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source)

    def test_same_name_different_grant_and_revocation(self):
        source, (item,) = self.fire()
        with self.store.tx() as db:
            other = self.store.grant(db, "workbench", uid(), "Lab", self.root / "other", True, False,
                                     workbench=True)
        with self.assertRaises(Reject):
            runs.recent(source[0], (other, *source[1][1:]), source[2], item)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source)

    def test_replaced_root(self):
        source, (item,) = self.fire()
        self.root.rename(self.base / "before")
        self.root.mkdir()
        self.assertFalse(runs.unchanged(*source, item))
        with self.assertRaises(Reject):
            runs.recent(*source, item)

    def test_no_error_page_or_internal_text(self):
        source, (item,) = self.fire()
        self.change(item.task, output="<html>bad gateway</html>", phase="failed", reason="internal")
        (item,) = runs.recent(*source)[0]
        self.assertEqual(item.phase, "failed")
        self.assertEqual(runs.recent(*source, item)[1], "")

    def failed_slot(self, text=""):
        self.post(self.command())
        self.tick(5)

        def fail(t, *_):
            self.change(t["id"], output=text)
            raise Reject("timeout")

        with patch.object(self.worker, "run", side_effect=fail) as call:
            self.assertTrue(self.worker.next_task())
            call.assert_called_once()
        source = self.scope()
        item, = runs.recent(*source)[0]
        self.assertEqual((item.phase, item.notice), ("failed", "timeout"))
        return source, item

    def test_empty_failure_reopens_without_follow_or_resume(self):
        draft = workbench.draft(self.store, self.grant, self.t["id"])
        draft = workbench.draft(self.store, self.grant, self.t["id"],
                                dict(draft, content="keep", anchor=4, cursor=1))
        source, item = self.failed_slot()
        for _ in range(2):
            row, = runs.recent(*self.scope())[0]
            self.assertEqual(row, item)
            note, body = schedule_panel._run_text(lambda en, zh: zh, row, runs.recent(*source, row)[1])
            self.assertEqual((note, body), ("操作超时。", ""))
            self.assertTrue(runs.unchanged(*source, row))
        with self.store.tx() as db:
            self.assertFalse(workbench.get_task(self.store, db, item.task).get("nextTask"))
            receipts = db.execute("SELECT COUNT(*) FROM local_ops WHERE origin LIKE 'schedule:%'").fetchone()
            self.assertEqual(receipts[0], 1)
        self.assertEqual(self.count(), 2)
        self.assertFalse(self.worker.next_task())
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), draft)

    def test_unknown_effect_precedes_text_and_known_reason(self):
        source, failed = self.failed_slot("Not proof of success")
        for extra in (dict(inFlight="pending"), dict(uncertain=["unknown"], inFlight=None)):
            self.change(failed.task, **extra)
            row, = runs.recent(*source)[0]
            self.assertEqual((row.phase, row.notice), ("failed", "unknownEffect"))
            self.assertFalse(runs.unchanged(*source, failed))
            value = runs.recent(*source, row)[1]
            self.assertEqual(value, "")
            note, body = schedule_panel._run_text(lambda en, zh: en, row, value)
            self.assertEqual((note, body), ("Outcome unknown. Check what changed before taking further action.", ""))
        self.assertFalse(self.worker.next_task())

    def test_interruption_untrusted_reason_and_completed_control(self):
        source, (item,) = self.fire()
        def en(english, chinese):
            return english

        self.assertEqual(schedule_panel._run_text(en, item, runs.recent(*source, item)[1]), ("", "agent reply"))
        for reason, note in (("serviceRestarted", "Interrupted by a service restart."),
                             ("reviewApproval", "No further details available."),
                             ("opaque raw failure", "No further details available.")):
            self.change(item.task, phase="interrupted", reason=reason, output="<html>bad gateway</html>")
            current, = runs.recent(*source)[0]
            self.assertEqual(schedule_panel._run_text(en, current, runs.recent(*source, current)[1]), (note, ""))
            self.assertFalse(runs.unchanged(*source, item))

    def test_partial_failure_back_late_and_revoked(self):
        source, item = self.failed_slot("Completed · 已完成")
        w = Mock(root=self.store.root, closed=False, state=dict(taskSchedules=True))
        w.modal.return_value = Mock(), Mock()
        ui = Mock()
        ui.tr = lambda en, zh: en
        callbacks, widgets, pending = {}, {}, []

        def label(text="", style="", *_, **opts):
            widget = Mock()
            widget.get_text.return_value = text
            widget.set_text.side_effect = lambda v: setattr(widget.get_text, "return_value", v)
            if opts.get("visible") is False:
                widgets["report"] = widget
            if opts.get("selectable"):
                widgets["output"] = widget
            return widget

        def button(title, activate, *_, **opts):
            callbacks[title] = activate
            return Mock()

        def read(**request):
            self.assertEqual(request, dict(self.key, mode="list"))
            return self.post(request)

        ui.label.side_effect, ui.button.side_effect = label, button
        w.call.side_effect = read
        w.async_call.side_effect = lambda work, done: pending.append((work(), done))
        schedule_panel.show(w, ui, source[1], parent=Mock(), current_owner=lambda: True)
        report, output = widgets["report"], widgets["output"]

        def deliver():
            value, done = pending.pop(0)
            done(value)

        deliver()
        callbacks["Open Task"]()
        deliver()
        self.assertEqual(report.get_text(), "The operation timed out.\nPartial reply · Not completed")
        report.set_visible.assert_called_with(True)
        self.assertEqual(output.get_text(), "Completed · 已完成")
        poll = ui.glib.timeout_add.call_args.args[1]
        poll()
        callbacks["Back"]()
        deliver()  # Detail completed after Back. It must not restore either field.
        self.assertEqual((report.get_text(), output.get_text()), ("", ""))
        deliver()
        callbacks["Open Task"]()
        self.assertEqual(len(pending), 1)
        with self.store.tx() as db:
            self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        deliver()
        self.assertEqual(report.get_text(), "")
        report.set_visible.assert_called_with(False)
        self.assertEqual(output.get_text(), "Run unavailable. Return to check the schedule.")
        self.assertFalse(runs.unchanged(*source, item))
        w.select.assert_not_called()
        w.send.assert_not_called()
        self.assertFalse(pending)
        self.assertEqual(w.call.call_count, 5)
        self.assertFalse(self.worker.next_task())

    def test_identical_reply_a_b_a_late_poll_cannot_own_reopened_a(self):
        from inspect import getclosurevars

        draft = workbench.draft(self.store, self.grant, self.t["id"])
        draft = workbench.draft(self.store, self.grant, self.t["id"],
                                dict(draft, content="keep", anchor=4, cursor=1))
        # B completed before A. A failure cannot cause a later scheduled follow.
        text = "Completed · 已完成"
        _, (first,) = self.fire()
        self.change(first.task, output=text)
        self.now += 3599
        self.clock = sched.Clock(lambda: self.now)
        self.tick(1)

        def timeout(t, *_):
            self.change(t["id"], output=text)
            raise Reject("timeout")

        with patch.object(self.worker, "run", side_effect=timeout) as run:
            self.assertTrue(self.worker.next_task())
            run.assert_called_once()
        source = self.scope()
        a, b = runs.recent(*source)[0]
        self.assertEqual((a.phase, a.notice, b.phase, b.task), ("failed", "timeout", "completed", first.task))
        self.assertEqual(a.due - b.due, 3600)
        self.assertNotEqual(a.task, b.task)
        self.assertNotEqual(a.run, b.run)
        self.assertEqual(a.due, self.now)

        def snapshot():
            with self.store.tx() as db:
                plan = sched.read(db, self.key["thread"])
                self.assertEqual(plan["revision"], source[2])
                for item in (a, b):
                    row = workbench.get_task(self.store, db, item.task)
                    self.assertEqual((row["run"], row["version"]), (item.run, item.version))
                    self.assertEqual((workbench.view(row, True)["title"], row["prompt"], row["output"]),
                                     ("next", "next", text))
                    op = db.execute("SELECT receipt FROM local_ops WHERE origin=?",
                                    (f"schedule:{plan['id']}:{item.due}",)).fetchone()
                    self.assertEqual(sched.record(op[0]), {"task": item.task})
                return (plan, [tuple(r) for r in db.execute("SELECT * FROM tasks ORDER BY id")],
                        [tuple(r) for r in db.execute("SELECT * FROM local_ops ORDER BY id")])

        before = snapshot()
        self.assertEqual(len(before[1]), 3)
        w = Mock(root=self.store.root, closed=False, state=dict(taskSchedules=True))
        w.modal.return_value = Mock(), Mock()
        ui = Mock()
        ui.tr = lambda en, zh: en
        widgets, rows, pending = {}, [], []

        def label(value="", style="", *_, **opts):
            widget = Mock()
            widget.get_text.return_value = value
            widget.set_text.side_effect = lambda v: setattr(widget.get_text, "return_value", v)
            if not value and style == "title":
                widgets["heading"] = widget
            if opts.get("visible") is False:
                widgets["report"] = widget
            if opts.get("selectable"):
                widgets["output"] = widget
            return widget

        def button(title, activate, *_, **opts):
            widget = Mock()
            if title == "Open Task":
                rows.append((activate, widget))
            elif title == "Back":
                widgets["back"] = activate
            return widget

        def read(**request):
            self.assertEqual(request, dict(self.key, mode="list"))
            return self.post(request)

        def take(item=None):
            self.assertEqual(len(pending), 1)
            value, done = pending.pop()
            state = getclosurevars(done).nonlocals
            self.assertIs(state["polling"], state["token"])
            if item is None:
                self.assertIsNone(state["target"])
                self.assertEqual((value["revision"], value["runs"]), (source[2], [a, b]))
                done(value)
                return
            self.assertEqual(state["target"], (source[2], item))
            self.assertEqual(value, text)
            return value, done, state["token"]

        def open_row(item):
            click, button = rows[-2 if item == a else -1]
            caption = schedule_panel.date(item.due) + (" · Failed" if item == a else " · Completed")
            self.assertEqual(button.update_property.call_args.args[1], ["Open Task · " + caption])
            click()
            self.assertEqual(widgets["heading"].get_text(), caption)
            self.assertEqual((report.get_text(), output.get_text()), ("", "Loading…"))
            return take(item)

        ui.label.side_effect, ui.button.side_effect = label, button
        w.call.side_effect = read
        w.async_call.side_effect = lambda work, done: pending.append((work(), done))
        note = "The operation timed out.\nPartial reply · Not completed"
        with patch.object(runs, "unchanged", wraps=runs.unchanged) as fence, \
             patch.object(sched, "dispatch") as dispatch, patch.object(self.worker, "next_task") as execute:
            schedule_panel.show(w, ui, source[1], parent=Mock(), current_owner=lambda: True)
            report, output = widgets["report"], widgets["output"]
            poll = ui.glib.timeout_add.call_args.args[1]
            take()
            value, done, _ = open_row(a)
            done(value)
            self.assertEqual((report.get_text(), output.get_text()), (note, text))
            self.assertTrue(poll())
            old_a, late_a, token_a = take(a)
            widgets["back"]()
            take()
            value, done, _ = open_row(b)
            done(value)
            self.assertEqual((report.get_text(), output.get_text()), ("", text))
            report.set_visible.assert_called_with(False)
            self.assertTrue(poll())
            old_b, late_b, token_b = take(b)
            widgets["back"]()
            take()
            value, done, current = open_row(a)
            self.assertIsNot(current, token_a)
            self.assertIsNot(current, token_b)
            late_a(old_a)  # Same revision, due, run, version and text. Only the poll changed.
            self.assertIs(getclosurevars(done).nonlocals["polling"], current)
            self.assertEqual((report.get_text(), output.get_text()), ("", "Loading…"))
            self.assertEqual(fence.call_count, 2)
            done(value)
            self.assertEqual((report.get_text(), output.get_text()), (note, text))
            report.set_visible.assert_called_with(True)
            late_b(old_b)
            self.assertEqual((report.get_text(), output.get_text()), (note, text))
            report.set_visible.assert_called_with(True)
            self.assertEqual([c.args for c in fence.call_args_list], [(*source, item) for item in (a, b, a)])
            self.assertFalse(pending)
            self.assertEqual(w.call.call_count, 8)
            w.select.assert_not_called()
            w.send.assert_not_called()
            dispatch.assert_not_called()
            execute.assert_not_called()
        self.assertTrue(snapshot() == before)
        self.assertEqual(workbench.draft(self.store, self.grant, self.t["id"]), draft)


class ScheduleEntry(unittest.TestCase):
    def schedule_form(self):
        w, ui = Mock(closed=False), Mock()
        ui.tr = lambda en, zh: en
        w.modal.return_value = Mock(), Mock()
        actions = {}

        def button(title, click, *args, **kwargs):
            actions[title] = click
            return Mock()

        ui.button.side_effect = button
        editor = ui.gtk.TextView.return_value
        buf = editor.get_buffer.return_value
        buf.get_bounds.return_value = (0, 0)
        due = (schedule_panel.datetime.now() + schedule_panel.timedelta(days=2)).strftime("%Y-%m-%d 12:34")
        ui.gtk.Entry.return_value.get_text.return_value = due
        ui.gtk.DropDown.new_from_strings.return_value.get_selected.return_value = 1
        ui.gtk.SpinButton.new_with_range.return_value.get_text.return_value = "12"
        key = ("project", "task", "run", "thread", 1)
        with patch.object(schedule_panel, "available", return_value=True):
            schedule_panel.show(w, ui, key, parent=Mock(), current_owner=lambda: True)
        _, done = w.async_call.call_args.args
        done(dict(available=True, revision="old", binding="model", plan=None))
        actions["New schedule"]()
        w.async_call.reset_mock()
        return w, ui, actions, due

    def test_invalid_hours_survive_formatting_until_corrected(self):
        w, ui, actions, due = self.schedule_form()
        buf = ui.gtk.TextView.return_value.get_buffer.return_value
        buf.get_text.return_value = "Follow up"
        step = ui.gtk.SpinButton.new_with_range.return_value
        output = dict(c.args for c in step.connect.call_args_list)["output"]
        for raw in ("", "0", "169", "1.9", "1,9", "1．9", "167.9", "abc", "1e2",
                    "1.00000000000000001", "9" * 5000):
            with self.subTest(raw=raw[:24]):
                step.get_text.return_value = raw
                self.assertTrue(output(step))
                step.grab_focus.reset_mock()
                actions["Schedule"]()
                step.grab_focus.assert_called_once()
                step.set_text.assert_not_called()
                buf.set_text.assert_not_called()
                w.async_call.assert_not_called()
        step.get_text.return_value = "168"
        self.assertFalse(output(step))
        actions["Schedule"]()
        actions["Schedule"]()
        w.async_call.assert_called_once()
        w.async_call.call_args.args[0]()
        w.call.assert_called_once()
        saved = w.call.call_args.kwargs
        self.assertEqual((saved["hours"], saved["due"], saved["text"]),
                         (168, schedule_panel.minute(due), "Follow up"))
        self.assertEqual((saved["revision"], saved["binding"]), ("old", "model"))

    def test_exact_hours_and_hidden_interval(self):
        for raw, repeating, hours in (("1", 1, 1), ("12.0", 1, 12), ("024", 1, 24), ("169", 0, 0)):
            with self.subTest(raw=raw):
                w, ui, actions, _ = self.schedule_form()
                ui.gtk.TextView.return_value.get_buffer.return_value.get_text.return_value = "Follow up"
                ui.gtk.DropDown.new_from_strings.return_value.get_selected.return_value = repeating
                ui.gtk.SpinButton.new_with_range.return_value.get_text.return_value = raw
                actions["Schedule"]()
                w.async_call.assert_called_once()
                w.async_call.call_args.args[0]()
                self.assertEqual(w.call.call_args.kwargs["hours"], hours)

    def test_full_local_time_is_checked_before_sending(self):
        w, ui, actions, due = self.schedule_form()
        buf = ui.gtk.TextView.return_value.get_buffer.return_value
        buf.get_text.return_value = "Follow up"
        when = ui.gtk.Entry.return_value
        # Model replacing the selected text under the Entry's actual character limit.
        limit = ui.gtk.Entry.call_args.kwargs.get("max_length") or None
        for text in (due + ":59", due + " UTC", due + "+09:00"):
            with self.subTest(text=text):
                when.get_text.return_value = text[:limit]
                when.grab_focus.reset_mock()
                actions["Schedule"]()
                w.async_call.assert_not_called()
                when.grab_focus.assert_called_once()
                when.set_text.assert_not_called()
                buf.set_text.assert_not_called()
        when.get_text.return_value = (" " + due + " ")[:limit]
        actions["Schedule"]()
        actions["Schedule"]()
        w.async_call.assert_called_once()
        work, _ = w.async_call.call_args.args
        work()
        w.call.assert_called_once()
        saved = w.call.call_args.kwargs
        self.assertEqual((saved["text"], saved["hours"], saved["due"]),
                         ("Follow up", 12, schedule_panel.minute(due)))

    def test_rejected_paste_can_be_corrected_before_sending(self):
        w, ui, actions, due = self.schedule_form()
        editor = ui.gtk.TextView.return_value
        buf = editor.get_buffer.return_value
        for value in ("a\u00a0b", "a\u200bb", "a\u200db", "a\u2028b", " ", "⟨credential:sample⟩", "大" * 5462):
            with self.subTest(value=value[:8]):
                buf.get_text.return_value = value
                editor.grab_focus.reset_mock()
                actions["Schedule"]()
                w.async_call.assert_not_called()
                editor.grab_focus.assert_called_once()
                buf.set_text.assert_not_called()
                with self.assertRaises(Reject):
                    sched.instruction(value)
        buf.get_text.return_value = "  复核\nA\tB  "
        w.call.assert_not_called()
        actions["Schedule"]()
        actions["Schedule"]()
        w.async_call.assert_called_once()
        work, _ = w.async_call.call_args.args
        work()
        w.call.assert_called_once()
        saved = w.call.call_args.kwargs
        self.assertEqual((saved["text"], saved["hours"], saved["due"]),
                         ("复核\nA\tB", 12, schedule_panel.minute(due)))
        self.assertEqual((saved["revision"], saved["binding"]), ("old", "model"))

    def test_original_service_limit_and_line_breaks(self):
        value = "大" * 5461 + "a"
        self.assertEqual(sched.instruction(value), value)
        with self.assertRaises(Reject):
            sched.instruction(value + "b")
        self.assertEqual(sched.instruction("  a\r\nb\tc  "), "a\r\nb\tc")


if __name__ == "__main__":
    unittest.main()
