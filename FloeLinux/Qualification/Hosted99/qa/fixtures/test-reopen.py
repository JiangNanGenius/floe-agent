# SPDX-License-Identifier: MPL-2.0
"""Point cases only. Run in the existing restricted unit and Runs interpreters separately."""
import os
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock, patch

assert __debug__ and sys.flags.isolated and sys.dont_write_bytecode
assert os.geteuid() != 0 and os.environ["FLOE_DISPOSABLE_QA"] == "1"
assert Path.cwd() == Path("/work/app") and not os.access(".", os.W_OK)
scripts = Path("/work/driver/Scripts")


class Reopen(unittest.TestCase):
    def check(self, w, dialog, allowed, *, late=None, queued=True, expiry=None, busy=False, registered=True):
        import desktop
        import schedule_panel
        import store
        pending = []
        original = store.verify_root

        def local_only(path, private=False):
            self.assertTrue(private, "project directory checked on the activation or delivery path")
            return original(path, private)

        def directory(path, private=False):
            if not private:
                # No writer reservation may span a potentially slow mount check.
                with store.Store(w.root).tx(timeout=0):
                    pass
            return original(path, private)

        dialog.get_visible.return_value = dialog.get_modal.return_value = True
        dialog.get_transient_for.return_value = w.win
        dialog.is_active.return_value = True
        for window in (dialog, w.win):
            window.present.reset_mock()
            window.unminimize.reset_mock()
        def activate():
            desktop._present_workbench(w.win, lambda: registered)

        with patch.object(desktop, "gtk", create=True) as gtk, \
                patch.object(w, "async_call", side_effect=lambda *pair: pending.append(pair)), \
                patch.object(store, "verify_root", side_effect=local_only):
            gtk.Window.list_toplevels.return_value = [dialog]
            activate()
            activate()
            self.assertEqual(len(pending), int(queued))
            w.win.unminimize.assert_not_called()
            dialog.present.assert_not_called()
            if queued:
                work, done = pending.pop()
                with patch.object(store, "verify_root", side_effect=directory) as roots:
                    try:
                        result = work()
                    except schedule_panel.task_schedule.ERRORS:
                        result = None
                if allowed or late or expiry or busy or not registered:
                    self.assertIs(result, True)
                    self.assertTrue(any(len(c.args) == 1 and not c.kwargs for c in roots.call_args_list))
                if expiry:
                    ms, expire = expiry.glib.timeout_add.call_args.args
                    self.assertEqual(ms, 1200)
                    self.assertFalse(expire())
                activate()
                self.assertFalse(pending)
                if late:
                    with patch.object(store, "verify_root", original):
                        late()
                if busy:
                    with store.Store(w.root).tx(timeout=0):
                        done(result)
                else:
                    done(result)
                done(result)  # A callback can never be consumed twice.
            self.assertIsNone(vars(w).get("_schedule_check"))
        self.assertEqual(w.win.unminimize.call_count, int(allowed))
        self.assertEqual(dialog.unminimize.call_count, int(allowed))
        self.assertEqual(dialog.present.call_count, int(allowed))
        w.win.present.assert_not_called()
        dialog.close.assert_not_called()
        w.send.assert_not_called()
        w.select.assert_not_called()

    def test_device_detail_before_next_refresh(self):
        ns = runpy.run_path(str(scripts / "test-conversation-modes.py"))
        case = ns["DeviceCenter"]()
        self.addCleanup(case.doCleanups)
        case.setUp()
        w = case.w
        w.win, w.send, w.select, w.call = Mock(), Mock(), Mock(), Mock()
        with case.store.tx() as db:
            t = ns["tasks"].load(db, case.cid, case.peer)
            t["output"] = "local receipt"
            ns["tasks"].finish(db, t, "completed")
        ui, pending = case.open_center()
        dialog = w.modal.return_value[0]
        button = Mock()
        button.get_root.return_value = dialog
        ui.button.side_effect = lambda title, *a, **kw: button if title == "Lab" else Mock()
        value, done = pending.pop()
        done(value)
        button.connect.call_args.args[1](button)
        ui.gtk.Stack.return_value.set_visible_child_name.assert_called_with("detail")
        self.assertIn("local receipt", [c.args[0] for c in ui.label.call_args_list])
        ui.clear.reset_mock()
        self.check(w, dialog, True)
        self.check(w, dialog, False, expiry=ui)
        self.check(w, dialog, False, busy=True)
        self.check(w, dialog, False, registered=False)
        self.check(w, dialog, False, late=lambda: setattr(w, "center", False))
        self.check(w, dialog, False, queued=False)
        w.center = True
        with case.store.tx():
            self.check(w, dialog, False, queued=False)
        self.check(w, dialog, True)

        def revoke():
            with case.store.tx() as db:
                case.store.revoke(db, case.peer, case.project)

        self.check(w, dialog, False, late=revoke)
        self.check(w, dialog, False)
        with case.store.tx() as db:
            case.store.grant(db, case.peer, case.project, "Lab", case.root, True, False)
        self.check(w, dialog, False)
        self.assertFalse(pending)
        w.call.assert_not_called()
        w.flush.assert_called_once_with(timeout=0.025)
        ui.clear.assert_not_called()

    def test_schedule_source_before_next_refresh(self):
        ns = runpy.run_path(str(scripts / "test-schedule-runs.py"))

        class Fixture(ns["Runs"]):
            def run_one(self, task, value):
                engine = scripts.parent / "synthetic"
                self.assertEqual(self.worker.engine, self.engine)
                self.assertEqual(self.engine.read_bytes(), engine.read_bytes())
                self.worker.engine = engine
                return super().run_one(task, value)

        case = Fixture()
        self.addCleanup(case.doCleanups)
        case.setUp()
        first = case.command()
        case.post(first)
        case.tick(5)
        self.assertTrue(case.worker.next_task())
        child = case.read(dict(id=case.read(case.t)["nextTask"]))
        case.bind(child)
        panel = ns["schedule_panel"]
        w = Mock(root=case.store.root, page="task", closed=False, temp=None, snapshot=child,
                 project=child["projectID"], task=child["id"], generation=7, state=dict(taskSchedules=True))
        w.scope_available.return_value = w.inspector.allowed.return_value = True
        w.call.side_effect = lambda **req: case.post(req)
        ui = Mock()
        ui.tr = lambda en, zh: en

        def opened():
            w.modal.return_value = Mock(), Mock()
            ui.label.reset_mock()
            dialog = panel.show(w, ui, panel.task_inspector.owner(w))
            work, done = w.async_call.call_args.args
            done(work())
            return dialog, [c.args[0] for c in ui.label.call_args_list]

        with patch.object(ns["sched"], "dispatch") as dispatch, patch.object(case.worker, "next_task") as execute:
            popup, labels = opened()
            self.assertIn("This schedule triggered this turn. Scheduled for " + panel.date(first["due"]), labels)
            self.check(w, popup, True)
            saved = case.base / "saved-root"
            case.root.rename(saved)
            case.root.mkdir()
            try:
                self.check(w, popup, False)
            finally:
                case.root.rmdir()
                saved.rename(case.root)
            self.check(w, popup, True)
            self.check(w, popup, False, expiry=ui)
            self.check(w, popup, False, late=lambda: setattr(w, "generation", w.generation + 1))
            self.check(w, popup, False, queued=False)
            popup, _ = opened()
            self.check(w, popup, True)
            self.check(w, popup, False, late=lambda: case.post(case.command(text=first["text"])))
            self.check(w, popup, False)
            popup, labels = opened()
            self.assertIn("Current schedule for this conversation", labels)
            self.check(w, popup, True)

            def replace_grant():
                with case.store.tx() as db:
                    case.store.grant(db, "workbench", case.project, "Lab", case.root, True, False, workbench=True)

            self.check(w, popup, False, late=replace_grant)
            self.check(w, popup, False)
            self.assertEqual((w.async_call.call_count, w.call.call_count), (3, 3))
            self.assertTrue(all(c.kwargs == dict(case.key, mode="list") for c in w.call.call_args_list))
            dispatch.assert_not_called()
            execute.assert_not_called()
