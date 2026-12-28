#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the real copy editor callbacks without a display."""

from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
import reading_panel


class Window:
    def __init__(self):
        self.closed = False
        self.signals = {}
        self.focus = None

    def connect(self, signal, callback):
        self.signals.setdefault(signal, []).append(callback)

    def get_focus(self):
        return self.focus

    def close(self):
        if self.closed or any(cb(self) for cb in self.signals.get("close-request", [])):
            return
        self.closed = True
        for cb in self.signals.get("unrealize", []):
            cb(self)


class Copy(unittest.TestCase):
    def setUp(self):
        browser = self.browser = Mock()
        ui, w = self.ui, self.w = browser.ui, browser.window
        w.closed, w.page, w.project, w.task, w.generation = False, "files", "a", "turn", 1
        self.dialog = Window()
        self.windows = [self.dialog]
        self.actions = {}
        self.current = True
        self.expected_prompt = "Discard Unsaved Changes?"

        def modal(title, parent=None, **kw):
            if parent is None:
                return self.dialog, Mock()
            self.assertIs(parent, self.dialog)
            self.assertEqual(title, self.expected_prompt)
            self.windows.append(Window())
            return self.windows[-1], Mock()

        def button(title, callback, *args, **kw):
            self.actions[title] = callback
            return Mock()

        ui.tr = lambda en, zh: en
        ui.button.side_effect = button
        w.modal.side_effect = modal
        self.layout = ui.margins.return_value
        self.layout.get_sensitive.return_value = True
        self.layout.set_sensitive.side_effect = lambda v: setattr(self.layout.get_sensitive, "return_value", v)
        self.buf = ui.gtk.TextView.return_value.get_buffer.return_value
        self.buf.get_bounds.return_value = (0, 1)
        self.buf.set_text.side_effect = lambda s: setattr(self.buf.get_text, "return_value", s)
        self.name = ui.gtk.Entry.return_value
        self.name.get_text.return_value = "another.docx"
        self.open_editor("a")

    def open_editor(self, project):
        browser = self.browser
        browser.fixed, browser.project, browser.generation = False, project, 3
        fields = [dict(id=str(i), label=str(i), text=value, editable=True)
                  for i, value in enumerate(("First", "Second"))]
        reading_panel.copy_editor(browser, project, "memo.docx", {
            "view": dict(fields=fields, kind="docx"), "office_owner": ("db", project, "memo.docx"),
            "stamp": ((1, 2),),
        }, lambda: self.current)

    def select(self, index):
        options = self.ui.gtk.DropDown.new_from_strings.return_value
        options.get_selected.return_value = index
        options.connect.call_args.args[1]()

    def prompt(self):
        self.buf.set_text("Edited")
        self.dialog.close()
        self.assertFalse(self.dialog.closed)
        return self.windows[-1]

    def conflict(self):
        self.buf.set_text("Edited")
        self.actions[self.ui.tr("Save a copy", "另存副本")]()
        decision = reading_panel.local.OfficeConflict(("db", "a", "memo.docx"), (1,), (2,),
                                                      "another.docx", "edits")
        self.expected_prompt = self.ui.tr("Original changed", "原件已更改")
        self.w.async_call.call_args.args[1](decision)
        self.expected_prompt = "Discard Unsaved Changes?"
        self.assertFalse(self.windows[-1].closed)
        self.assertFalse(self.dialog.closed)
        return decision

    def test_conflict_cancel_and_stale_action(self):
        self.conflict()
        old = self.actions["Save My Version as a Copy"]
        self.actions["Keep Editing"]()
        self.assertTrue(self.windows[-1].closed)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.assertEqual(self.name.get_text(), "another.docx")
        self.conflict()
        old()
        self.assertFalse(self.windows[-1].closed)
        self.windows[-1].close()
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.w.async_call.call_count, 2)
        self.browser.open.assert_not_called()

    def test_decision_only_saves_frozen_edits_once(self):
        decision = self.conflict()
        act = self.actions["Save My Version as a Copy"]
        act()
        act()
        self.actions["Save a copy"]()
        self.assertEqual(self.w.async_call.call_count, 2)
        work, done = self.w.async_call.call_args.args
        ticket = reading_panel.local.OfficeCopy("a", "another.docx", (1, 2))
        with patch.object(reading_panel.local, "copy_document", return_value=ticket) as save:
            value = work()
            self.assertEqual(save.call_args.args[4:6], ("another.docx", {"0": "Edited"}))
            self.assertIs(save.call_args.kwargs["confirmed"], decision)
            done(value)
            done(value)
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_called_once_with(
            "a", self.browser.folder, ticket.path, preview_filter=self.browser.preview_filter, saved_copy=ticket
        )

    def test_conflict_changed_input_cannot_use_old_button(self):
        self.conflict()
        self.buf.set_text("Edited again")
        self.actions["Save My Version as a Copy"]()
        self.w.async_call.assert_called_once()
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.buf.get_text(), "Edited again")
        self.assertTrue(self.layout.get_sensitive())

    def test_reload_explains_when_edits_are_discarded_in_chinese(self):
        self.dialog.close()
        self.dialog = Window()
        self.ui.tr = lambda en, zh: zh
        self.open_editor("a")
        self.conflict()
        self.ui.label.assert_any_call(
            "副本保留打开时的内容和你的修改，不合并外部更改。重新加载成功后才会放弃当前修改。",
            "small", True,
        )
        self.actions["放弃修改并重新加载"]()
        self.assertFalse(self.dialog.closed)
        self.assertFalse(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "Edited")
        self.w.async_call.call_args.args[1](None)
        self.ui.label.return_value.set_text.assert_called_with("未能重新加载，当前修改仍在。")
        self.assertFalse(self.dialog.closed)
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "Edited")
        self.browser.open.assert_not_called()

    def test_explicit_reload_failure_and_changed_again_keep_editor(self):
        for result in (None, {"stamp": (2,)}):
            self.conflict()
            self.actions["Discard Changes and Reload"]()
            with patch.object(reading_panel.local, "reload_current", return_value=False):
                self.w.async_call.call_args.args[1](result)
            self.ui.label.return_value.set_text.assert_called_with("Reload failed. Your edits are here.")
            self.assertTrue(self.layout.get_sensitive())
            self.assertFalse(self.dialog.closed)
            self.assertEqual(self.buf.get_text(), "Edited")
            self.assertEqual(self.name.get_text(), "another.docx")
            self.browser.open.assert_not_called()

    def test_reload_hands_off_checked_document_only(self):
        decision = self.conflict()
        self.ui.label.assert_any_call(
            "The new copy includes your edits to the version you opened, without external changes. "
            "Your edits are discarded only if the original reloads successfully.",
            "small", True,
        )
        self.actions["Discard Changes and Reload"]()
        self.assertFalse(self.dialog.closed)
        self.assertFalse(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "Edited")
        work, done = self.w.async_call.call_args.args
        document = {"stamp": (2,)}
        with patch.object(reading_panel.local, "read_document", return_value=document) as load, \
                patch.object(reading_panel.local, "reload_current", return_value=True) as valid:
            result = work()
            self.assertFalse(self.dialog.closed)
            self.browser.open.assert_not_called()
            done(result)
            self.assertIs(load.call_args.kwargs["expected"], decision)
            self.assertEqual(valid.call_args.args[-2:], (decision, document))
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_called_once_with(
            "a", self.browser.folder, "memo.docx", preview_filter=self.browser.preview_filter,
            checked_reload=document
        )

    def activate(self, *, allowed=True, registered=True, before_delivery=None):
        import desktop

        w = self.w
        for index, window in enumerate(self.windows):
            window.get_visible = lambda window=window: not window.closed
            window.is_active = window.get_modal = lambda: True
            window.get_transient_for = lambda index=index: self.dialog if index else w.win
            window.present, window.unminimize = Mock(), Mock()
        w.win.unminimize.reset_mock()
        count = w.async_call.call_count
        with patch.object(desktop, "gtk", Mock(), create=True) as gtk, \
                patch.object(reading_panel.local, "copy_activation", return_value=("verified",)) as verify, \
                patch.object(reading_panel.local, "copy_activation_current", return_value=allowed):
            gtk.Window.list_toplevels.return_value = self.windows
            for _ in range(2):
                desktop._present_workbench(w.win, lambda: registered)
            verify.assert_not_called()
            w.win.unminimize.assert_not_called()
            self.assertEqual(w.async_call.call_count, count + 1)
            work, done = w.async_call.call_args.args
            proof = work()
            verify.assert_called_once_with(w.root, "a", "memo.docx", ("db", "a", "memo.docx"), (1, 2))
            if before_delivery:
                before_delivery()
            done(proof)
        self.assertEqual(w.async_call.call_count, count + 1)
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.browser.open.assert_not_called()
        w.win.present.assert_not_called()

    def not_presented(self):
        self.w.win.unminimize.assert_not_called()
        for item in self.windows:
            item.unminimize.assert_not_called()
            item.present.assert_not_called()

    def test_activation_checks_whole_conflict_chain(self):
        self.conflict()
        prompt = self.windows[-1]
        self.activate(allowed=False)
        self.not_presented()
        self.assertFalse(prompt.closed)
        self.activate()
        self.w.win.unminimize.assert_called_once_with()
        self.dialog.unminimize.assert_called_once_with()
        self.dialog.present.assert_not_called()
        prompt.present.assert_called_once_with()
        self.activate(before_delivery=prompt.close)
        self.not_presented()

    def test_activation_during_reload_never_reloads_or_discards(self):
        self.conflict()
        self.actions["Discard Changes and Reload"]()
        _, done = self.w.async_call.call_args.args
        self.activate(allowed=False)
        self.not_presented()
        self.activate(registered=False)
        self.not_presented()
        self.activate()
        self.dialog.present.assert_called_once_with()
        self.assertFalse(self.layout.get_sensitive())
        self.activate(before_delivery=lambda: done(None))
        self.not_presented()
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.name.get_text(), "another.docx")
        self.activate(before_delivery=lambda: setattr(self.w, "task", "new task"))
        self.not_presented()

    def test_revoke_with_conflict_and_late_save(self):
        self.conflict()
        old = self.actions["Save My Version as a Copy"]
        self.current = False
        old()
        self.w.async_call.assert_called_once()
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.windows[-1].closed)
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_not_called()

    def test_switch_task_during_reload_cannot_open_into_new_task(self):
        self.conflict()
        self.actions["Discard Changes and Reload"]()
        self.w.task = "another"
        with patch.object(reading_panel.local, "reload_current") as valid:
            self.w.async_call.call_args.args[1]({"stamp": (2,)})
            valid.assert_not_called()
        self.browser.open.assert_not_called()
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.dialog.closed)

    def test_no_change_or_reverted(self):
        self.buf.set_text("Edited")
        self.select(1)
        self.select(0)
        self.buf.set_text("First")
        self.dialog.close()
        self.assertTrue(self.dialog.closed)
        self.assertEqual(len(self.windows), 1)

    def test_other_field_keep_and_explicit_discard(self):
        self.buf.set_text("Edited")
        self.select(1)
        self.dialog.close()
        self.dialog.close()
        self.assertEqual(len(self.windows), 2)
        old = self.actions["Discard Changes"]
        self.actions["Save a copy"]()
        self.w.async_call.assert_not_called()
        self.actions["Keep Editing"]()
        self.assertTrue(self.windows[-1].closed)
        self.assertFalse(self.dialog.closed)
        self.select(0)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.dialog.close()
        old()
        self.assertFalse(self.dialog.closed)
        self.actions["Discard Changes"]()
        self.assertTrue(self.dialog.closed)
        self.w.async_call.assert_not_called()

    def test_close_prompt_keeps_edits(self):
        self.prompt().close()
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.buf.get_text(), "Edited")
        self.assertEqual(self.name.get_text(), "another.docx")

    def test_save_conflict_and_retry(self):
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.dialog.close()
        self.actions["Save a copy"]()
        self.assertEqual(len(self.windows), 1)
        self.assertFalse(self.dialog.closed)
        self.w.async_call.assert_called_once()
        self.w.async_call.call_args.args[1](None)
        self.dialog.close()
        self.actions["Keep Editing"]()
        self.assertEqual(self.buf.get_text(), "Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1]("another.docx")
        self.assertTrue(self.dialog.closed)
        self.assertEqual(len(self.windows), 2)
        self.browser.open.assert_called_once_with(
            "a", self.browser.folder, "another.docx", preview_filter=self.browser.preview_filter
        )

    def test_office_copy_keeps_receipt_and_return_location(self):
        target = reading_panel.local.OfficeCopy("a", "docs/copy.docx", (1, 2))
        self.browser.folder = "docs"
        self.browser.preview_filter = (("source", (4, 9)), ("memo", 4, 1), "docs/memo.docx", 274.5)
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1](target)
        self.browser.open.assert_called_once_with(
            "a", "docs", target.path, saved_copy=target, preview_filter=self.browser.preview_filter
        )

    def test_revoke_while_prompt_visible(self):
        prompt = self.prompt()
        self.current = False
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.dialog.closed)
        self.assertTrue(prompt.closed)
        self.actions["Discard Changes"]()
        self.w.async_call.assert_not_called()

    def test_space_copy_survives_hidden_conversation_revoke(self):
        self.dialog.close()
        self.dialog = Window()
        self.open_editor("b")
        prompt = self.prompt()
        self.w.generation += 1
        watch = self.ui.glib.timeout_add.call_args.args[1]
        self.assertTrue(watch())
        self.assertFalse(prompt.closed)
        self.actions["Keep Editing"]()
        self.assertEqual(self.buf.get_text(), "Edited")
        self.actions["Save a copy"]()
        self.w.async_call.call_args.args[1]("another.docx")
        self.browser.open.assert_called_once_with(
            "b", self.browser.folder, "another.docx", preview_filter=self.browser.preview_filter
        )

    def test_space_copy_still_expires_with_its_own_pane_or_route(self):
        self.dialog.close()
        for field in ("panel", "task", "access"):
            with self.subTest(field=field):
                self.dialog = Window()
                self.open_editor("b")
                self.buf.set_text("Edited")
                self.w.generation += 1
                if field == "panel":
                    self.browser.generation += 1
                elif field == "task":
                    self.w.task = "other"
                else:
                    self.current = False
                self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
                self.assertTrue(self.dialog.closed)
                self.actions["Save a copy"]()
                self.w.async_call.assert_not_called()

    def test_failed_prompt_read_cannot_replace_a_copy_editor(self):
        import desktop

        self.dialog.close()
        w = self.w
        w.page, w.temp, w.failed_request = "task", None, None
        w.inspector_open = w.body.get_visible.return_value = w.feed.get_visible.return_value = True
        w.busy = w.composing = False
        w.edit = dict(operationID="original", revision=None, content="", files=[])
        w.files, w.contents.return_value = [], ""
        w.task_modes.return_value = ("agent",)
        w.scope_available.return_value = True
        w.snapshot = dict(id=w.task, projectID=w.project, run="run", status="failed",
                          taskMode="agent", failedPrompt="a" * 64)
        w.state = dict(tasks=[w.snapshot], modelBinding="model")
        w.sync_failed.side_effect = lambda: desktop.Window.sync_failed(w)
        self.browser.fixed, self.browser.project, self.browser.generation = True, w.project, 1

        with patch.object(desktop, "zh", False, create=True), patch.object(desktop, "Store") as store, \
                patch("desktop_ops.edit_failed") as write:
            for kind, leaf in (("text", "memo.txt"), ("docx", "memo.docx")):
                with self.subTest(kind=kind):
                    self.dialog = Window()
                    self.windows = [self.dialog]
                    self.name.get_text.return_value = "copy." + leaf.split(".")[-1]
                    desktop.Window.edit_failed(w)
                    self.assertIsNotNone(w.failed_request)
                    _, late = w.async_call.call_args.args
                    field = dict(id="1", label="1", text="First", editable=True)
                    reading_panel.copy_editor(self.browser, "a", leaf, {
                        "view": dict(fields=[field], kind=kind), "office_owner": ("db", "a", leaf),
                        "stamp": ((1, 2),),
                    }, lambda: self.current)
                    self.buf.set_text("Edited")
                    desktop.Window.select(w, "b", "other")
                    self.assertEqual(len(self.windows), 2)
                    self.actions["Keep Editing"]()
                    self.actions["Save a copy"]()
                    _, saved = w.async_call.call_args.args
                    self.assertIsNot(saved, late)
                    saved(None)
                    late(w.snapshot.copy())
                    write.assert_not_called()
                    store.assert_not_called()
                    w._switch.assert_not_called()
                    self.assertTrue(self.ui.glib.timeout_add.call_args.args[1]())
                    self.assertFalse(self.dialog.closed)
                    self.assertEqual(self.buf.get_text(), "Edited")
                    self.browser.open.assert_not_called()
                    self.assertIsNone(w.failed_request)
                    w.failed_button.set_sensitive.assert_called_with(True)
                    self.dialog.close()
                    self.actions["Discard Changes"]()
                    self.assertTrue(self.dialog.closed)
                    self.assertIsNone(w.copy_guard)

            # The user can explicitly request the original action again.
            desktop.Window.edit_failed(w)
            w.async_call.call_args.args[1](w.snapshot.copy())
            write.assert_called_once_with(store.return_value, w.snapshot, None)
            w._switch.assert_called_once_with("a", None, False, write.return_value)

    def _refresh_editor(self, office=False):
        import runpy
        import desktop
        import desktop_ops
        from store import uid

        self.dialog.close()
        fixture = runpy.run_path(str(Path(__file__).with_name("test-office-quote.py")))["Quote"]()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        w = self.w
        w.root, w.project, w.page = fixture.store.root, fixture.grant, "task"
        detail = desktop_ops.request(fixture.store, dict(action="compose", mode="start", taskMode="agent",
                                     projectID=w.project, files=[], text="test", operationID=uid()))
        w.task = detail["id"]
        state = dict(projects=[dict(id=w.project, folder=str(fixture.root), files=True)], tasks=[])
        w.state, w.snapshot = state, detail
        w.busy = w.loading = w.composing = False
        w.inspector_open, w.inspector.bound = True, None
        w.earlier.origin = w.reader.origin = w.schedule_window = w.temp = None
        w.reading_history, w.files, w.contents.return_value = False, [], ""
        w.task_files.permitted.return_value = [w.project]
        w.earlier.review.return_value = None
        w.pending_project, w.failed_request, w.edit = None, None, dict(content="draft")
        w.scope_available.side_effect = desktop.Window.scope_available
        w._refresh_lost.side_effect = lambda: desktop.Window._refresh_lost(w)
        self.dialog = Window()
        self.dialog.set_child = Mock()
        self.windows = [self.dialog]
        self.browser.fixed, self.browser.project = True, w.project
        path = fixture.name if office else "read.txt"
        snapshot = reading_panel.local.read_document(w.root, w.project, path, lambda: True)
        self.name.get_text.return_value = "copy" + Path(path).suffix
        reading_panel.copy_editor(self.browser, w.project, path, snapshot, lambda: bool(w.state and self.current))
        self.buf.set_text("unsaved 编辑")
        self.buf.get_iter_at_mark.return_value.get_offset.side_effect = [4, 1] * 10

        def refresh(*responses, delay=False):
            w.call.side_effect = list(responses)
            desktop.Window.refresh(w)
            read, finish = w.async_call.call_args.args
            try:
                value = read()
            except reading_panel.local.Reject:
                value = None
            if delay:
                return lambda: finish(value)
            finish(value)

        return fixture, state, detail, refresh

    def test_refresh_timeout_text_hidden_until_same_turn(self):
        fixture, state, detail, refresh = self._refresh_editor()
        w = self.w
        state = dict(state, tasks=[dict(id="successor", thread=detail["thread"], projectID=w.project)])
        later = dict(detail, nextTask="successor")
        refresh(state, later, {})
        w.select.assert_not_called()
        self.assertFalse(self.dialog.closed)
        refresh(TimeoutError())
        w.win.get_child().set_visible.assert_called_with(False)
        self.assertIsNone(w.state)
        import desktop
        self.assertFalse(desktop.Window.flush(w))
        self.assertFalse(self.layout.get_sensitive())
        self.assertIsNot(self.dialog.set_child.call_args.args[0], self.layout)
        self.assertTrue(self.ui.glib.timeout_add.call_args.args[1]())
        self.dialog.close()
        self.assertFalse(self.dialog.closed)
        calls = w.async_call.call_count
        self.actions["Save a copy"]()
        self.assertEqual(w.async_call.call_count, calls)
        refresh(state, TimeoutError())
        self.assertIsNone(w.state)
        refresh(state, later, {})
        w.win.get_child().set_visible.assert_called_with(True)
        self.dialog.set_child.assert_called_with(self.layout)
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        w.select.assert_not_called()
        self.assertFalse((fixture.root / "copy.txt").exists())
        self.browser.open.assert_not_called()

    def test_refresh_timeout_office_late_save_and_change(self):
        fixture, state, detail, refresh = self._refresh_editor(True)
        self.actions["Save a copy"]()
        work, late = self.w.async_call.call_args.args
        refresh(state, TimeoutError())
        with self.assertRaises(reading_panel.local.Reject):
            work()
        replacement = fixture.path.with_suffix(".new")
        replacement.write_bytes(fixture.path.read_bytes())
        replacement.replace(fixture.path)
        refresh(state, detail, {})
        late("copy.docx")
        self.assertFalse(self.dialog.closed)
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.browser.open.assert_not_called()
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        decision = work()
        self.assertIsInstance(decision, reading_panel.local.OfficeConflict)
        self.expected_prompt = "Original changed"
        done(decision)
        self.actions["Keep Editing"]()
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertFalse((fixture.path.parent / "copy.docx").exists())

    def test_refresh_timeout_regrant_before_delivery(self):
        fixture, state, detail, refresh = self._refresh_editor(True)
        refresh(TimeoutError())
        late = refresh(state, detail, {}, delay=True)
        with fixture.store.tx() as db:
            fixture.store.grant(db, "workbench", fixture.project, "Lab", fixture.root, True, False, workbench=True)
        late()
        self.assertTrue(self.dialog.closed)
        self.assertIsNone(self.w.state)
        self.assertIsNone(self.w.copy_guard)
        self.browser.open.assert_not_called()

    def test_refresh_timeout_new_folder(self):
        fixture, state, detail, refresh = self._refresh_editor(True)
        refresh(TimeoutError())
        folder = fixture.path.parent
        folder.rename(fixture.root / "former")
        folder.mkdir()
        fixture.path.write_bytes((fixture.root / "former" / fixture.path.name).read_bytes())
        refresh(state, detail, {})
        self.assertTrue(self.dialog.closed)
        self.assertIsNone(self.w.state)
        self.browser.open.assert_not_called()

    def test_refresh_timeout_text_changed_cannot_save(self):
        fixture, state, detail, refresh = self._refresh_editor()
        refresh(TimeoutError())
        path = fixture.root / "read.txt"
        path.write_text("outside")
        refresh(state, detail, {})
        self.assertFalse(self.dialog.closed)
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        with self.assertRaises(reading_panel.local.Reject):
            work()
        done(None)
        self.assertEqual(path.read_text(), "outside")
        self.assertFalse((fixture.root / "copy.txt").exists())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.browser.open.assert_not_called()

    def test_refresh_timeout_partial_reply_already_denied(self):
        _, state, _, refresh = self._refresh_editor()
        state = dict(state, projects=[dict(state["projects"][0], files=False)])
        refresh(state, TimeoutError())
        self.assertIsNone(vars(self.w).get("_copy_wait"))
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.dialog.closed)

    def test_refresh_timeout_wrong_run(self):
        _, state, detail, refresh = self._refresh_editor()
        refresh(TimeoutError())
        refresh(state, dict(detail, run="different"), {})
        self.assertTrue(self.dialog.closed)
        self.assertIsNone(self.w.state)
        self.browser.open.assert_not_called()

    def test_refresh_timeout_discard_drops_late_read(self):
        _, state, detail, refresh = self._refresh_editor()
        refresh(TimeoutError())
        late = refresh(state, detail, {}, delay=True)
        self.actions["Discard Changes and Close"]()
        late()
        self.assertTrue(self.dialog.closed)
        self.assertIsNone(self.w.state)
        self.assertIsNone(self.w.copy_guard)
        self.dialog.set_child.assert_called_once()
        self.browser.open.assert_not_called()

    def test_refresh_denied_never_suspends(self):
        _, state, _, refresh = self._refresh_editor()
        refresh(state, reading_panel.local.Reject("notShared"))
        self.assertIsNone(self.w.state)
        self.assertIsNone(vars(self.w).get("_copy_wait"))
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_not_called()

    def _publish_loses_editor(self, office):
        fixture, state, detail, refresh = self._refresh_editor(office)
        local = reading_panel.local
        target = fixture.path.with_name("copy.docx") if office else fixture.root / "copy.txt"
        self.actions["Save a copy"]()
        work, late = self.w.async_call.call_args.args
        stat, checks = local.os.stat, []

        def pause_at_last_stat(path, *args, **kwargs):
            result = stat(path, *args, **kwargs)
            if isinstance(path, str) and path.startswith(".floe-copy-") and "dir_fd" in kwargs:
                checks.append(path)
                if len(checks) == 2:  # after source validation, before creating the target
                    refresh(TimeoutError())
            return result

        with patch.object(local.os, "stat", side_effect=pause_at_last_stat), \
                patch.object(local.os, "link", wraps=local.os.link) as link:
            with self.assertRaisesRegex(local.Reject, "cancelled"):
                work()
            link.assert_not_called()
        self.assertIsNotNone(vars(self.w).get("_copy_wait"))
        self.assertFalse(target.exists())
        self.assertFalse(list(target.parent.glob(".floe-copy-*")))
        refresh(state, detail, {})
        late(None)
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertTrue(self.layout.get_sensitive())
        self.assertFalse(self.dialog.closed)
        self.browser.open.assert_not_called()
        self.assertFalse(target.exists())

    def test_copy_timeout_final_text_stat(self):
        self._publish_loses_editor(False)

    def test_copy_timeout_final_office_stat(self):
        self._publish_loses_editor(True)

    def _replace_run(self, fixture, detail):
        import tasks
        import workbench
        from store import uid

        with fixture.store.tx() as db:
            row = workbench.get_task(fixture.store, db, detail["id"])
            self.assertEqual(row["run"], detail["run"])
            row["run"] = uid()
            tasks.save(db, row)

    def test_copy_earlier_run_before_transaction(self):
        fixture, _, detail, _ = self._refresh_editor()
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        docs = reading_panel.local.docs
        render = docs.render_copy

        def changed(*args):
            result = render(*args)
            self._replace_run(fixture, detail)
            return result

        with patch.object(docs, "render_copy", side_effect=changed) as rendered, \
                patch.object(docs, "save_copy", wraps=docs.save_copy) as save:
            with self.assertRaisesRegex(reading_panel.local.Reject, "notShared"):
                work()
            rendered.assert_called_once()
            save.assert_not_called()
        done(None)
        self.assertFalse((fixture.root / "copy.txt").exists())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertTrue(self.layout.get_sensitive())
        self.browser.open.assert_not_called()

    def test_copy_already_linked_before_new_run(self):
        fixture, _, detail, _ = self._refresh_editor(True)
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        result = work()
        target = fixture.path.with_name("copy.docx")
        self.assertIsInstance(result, reading_panel.local.OfficeCopy)
        saved = target.read_bytes()
        self.assertIn("unsaved 编辑", reading_panel.local.docs.preview(target.name, saved)["text"])
        self._replace_run(fixture, detail)
        done(result)
        done(result)
        self.assertEqual(target.read_bytes(), saved)
        self.w.async_call.assert_called_once()
        self.browser.open.assert_not_called()
        self.assertFalse(self.dialog.closed)
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertIn("Check the destination", self.ui.label.return_value.set_text.call_args.args[0])

    def test_copy_already_linked_before_timeout(self):
        fixture, state, detail, refresh = self._refresh_editor()
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        result = work()
        target = fixture.root / "copy.txt"
        self.assertEqual(target.read_text(), "unsaved 编辑")
        refresh(TimeoutError())
        refresh(state, detail, {})
        count = self.w.async_call.call_count
        done(result)
        self.assertEqual(self.w.async_call.call_count, count)
        self.assertEqual(target.read_text(), "unsaved 编辑")
        self.assertIn("Check the destination", self.ui.label.return_value.set_text.call_args.args[0])
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertFalse(self.dialog.closed)
        self.browser.open.assert_not_called()

    def test_missing_text_timeout_during_close_keeps_hidden_edits(self):
        import desktop

        fixture, state, detail, refresh = self._refresh_editor()
        path = fixture.root / "read.txt"
        moved = path.with_name("moved.txt")
        self.dialog.close()
        prompt = self.windows[-1]
        discard = self.actions["Discard Changes"]
        path.rename(moved)
        refresh(TimeoutError())
        wait = self.w._copy_wait
        self.assertTrue(prompt.closed)
        discard()
        refresh(state, TimeoutError())
        refresh(state, detail, {})
        self.assertIsNotNone(wait)
        self.assertIs(self.w._copy_wait, wait)
        self.assertIn("Original not found", self.ui.label.return_value.set_text.call_args.args[0])
        self.assertFalse(self.layout.get_sensitive())
        self.assertIsNone(self.w.state)
        self.w.tools = self.w.close_prompt = None
        self.assertTrue(desktop.Window.close(self.w))
        self.w.finish_close.assert_not_called()
        calls = self.w.async_call.call_count
        self.actions["Save a copy"]()
        self.assertEqual(self.w.async_call.call_count, calls)
        moved.rename(path)
        refresh(state, detail, {})
        discard()
        self.assertIsNone(self.w._copy_wait)
        self.assertFalse(self.dialog.closed)
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.assertFalse((fixture.root / "copy.txt").exists())
        self.browser.open.assert_not_called()

    def test_missing_office_regrant_beats_deferred_hold(self):
        fixture, state, detail, refresh = self._refresh_editor(True)
        refresh(state, TimeoutError())
        fixture.path.rename(fixture.path.with_suffix(".moved"))
        refresh(state, detail, {})
        self.assertFalse(self.dialog.closed)
        self.assertFalse(self.layout.get_sensitive())
        late = refresh(state, detail, {}, delay=True)
        with fixture.store.tx() as db:
            fixture.store.grant(db, "workbench", fixture.project, "Lab", fixture.root, True, False, workbench=True)
        late()
        self.assertTrue(self.dialog.closed)
        self.assertIsNone(self.w._copy_wait)
        self.assertIsNone(self.w.copy_guard)
        self.assertIsNone(self.w.state)
        self.assertFalse(fixture.path.with_name("copy.docx").exists())
        self.browser.open.assert_not_called()

    def test_saved_text_hands_off_the_published_version(self):
        fixture, _, _, _ = self._refresh_editor()
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        receipt = work()
        local = reading_panel.local
        self.assertIs(type(receipt), local.SavedCopy)
        snapshot = local.read_document(self.w.root, self.w.project, "copy.txt", lambda: True)
        self.assertEqual(snapshot["content"], "unsaved 编辑")
        self.assertEqual(receipt, local.SavedCopy(self.w.project, "copy.txt", snapshot["stamp"]))
        other = fixture.root / "other.txt"
        other.write_bytes(snapshot["data"])
        other.replace(fixture.root / receipt.path)
        done(receipt)
        self.assertTrue(self.dialog.closed)
        current = local.read_document(self.w.root, self.w.project, receipt.path, lambda: True)
        self.assertEqual(current["data"], snapshot["data"])
        self.assertNotEqual(current["stamp"], receipt.stamp)
        self.browser.open.assert_called_once_with(
            self.w.project, self.browser.folder, "copy.txt",
            saved_copy=receipt, preview_filter=self.browser.preview_filter)

    def test_missing_office_conflict_preserves_opened_version_through_reopen(self):
        fixture, state, detail, refresh = self._refresh_editor(True)
        local = reading_panel.local
        moved = fixture.path.with_suffix(".moved")
        fixture.path.rename(moved)
        refresh(TimeoutError())
        refresh(state, detail, {})
        self.assertFalse(self.layout.get_sensitive())
        field = [f for f in fixture.snapshot["view"]["fields"] if f["editable"]][1]
        changed = local.docs.render_copy(fixture.name, moved.read_bytes(), {field["id"]: "outside"})
        fixture.path.write_bytes(changed)
        refresh(state, detail, {})
        self.assertTrue(self.layout.get_sensitive())
        self.assertEqual(self.buf.get_text(), "unsaved 编辑")
        self.actions["Save a copy"]()
        work, done = self.w.async_call.call_args.args
        decision = work()
        self.assertIsInstance(decision, local.OfficeConflict)
        self.expected_prompt = "Original changed"
        done(decision)
        target = fixture.path.with_name("copy.docx")
        self.assertFalse(target.exists())
        self.actions["Save My Version as a Copy"]()
        work, done = self.w.async_call.call_args.args
        receipt = work()
        self.assertIsInstance(receipt, local.OfficeCopy)
        self.assertEqual(receipt.path, "docs/copy.docx")
        saved = local.read_document(self.w.root, self.w.project, receipt.path, lambda: True)
        self.assertEqual(saved["stamp"], receipt.stamp)
        self.assertIn("unsaved 编辑", saved["content"])
        self.assertIn(field["text"], saved["content"])
        self.assertNotIn("outside", saved["content"])
        self.assertEqual(fixture.path.read_bytes(), changed)
        done(receipt)
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_called_once_with(
            self.w.project, self.browser.folder, receipt.path,
            saved_copy=receipt, preview_filter=self.browser.preview_filter)

    def test_owner_change_during_save(self):
        self.buf.set_text("Edited")
        self.actions["Save a copy"]()
        self.w.generation += 1
        self.assertFalse(self.ui.glib.timeout_add.call_args.args[1]())
        self.w.async_call.call_args.args[1]("late.docx")
        self.assertTrue(self.dialog.closed)
        self.browser.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
