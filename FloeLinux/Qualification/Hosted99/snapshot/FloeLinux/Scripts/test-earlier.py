#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real local chains with a synthetic view. No model, browser, device or GTK display."""

from pathlib import Path
import runpy
import socket
import threading
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop_ops
import history_panel
import host
import local_reading as local
import message_menu
from store import Reject, uid, encode
import tasks
import temporary


class Earlier(unittest.TestCase):
    def native(self, **req):
        # Consume large replies while the peer is writing, as in the GTK client.
        server = object.__new__(host.Host)
        server.store = self.store
        server.temporary_epoch = uid()
        left, right = socket.socketpair()
        with left, right:
            left.settimeout(5)
            left.sendall(encode(req))
            left.shutdown(socket.SHUT_WR)
            thread = threading.Thread(target=server.local_request, args=(right, threading.Semaphore()))
            thread.start()
            try:
                return host.read_local(left)
            finally:
                thread.join(5)
                self.assertFalse(thread.is_alive())

    row = base["Move"].row
    prepare = base["Move"].prepare

    def setUp(self):
        base["Move"].setUp(self)
        dialogue = []
        for i in range(27):
            dialogue.extend(
                [
                    dict(role="user", content=f"第{i}轮"),
                    dict(
                        role="assistant",
                        content="示例\n```py\n  print(42)\n```\n" + "长" * 5000 if i == 5 else f"回答 {i}",
                    ),
                ]
            )
        self.root = self.store.root
        self.key = temporary.Promotion().keep(
            self.root, self.native(action="desktop")["modelBinding"], dialogue, "草稿"
        )
        self.info = self.native(action="compose", mode="read", task=self.key)
        self.recent = tuple(r["id"] for r in self.info["history"])
        self.args = (self.key, self.info["run"], self.info["thread"], self.recent)

    def earlier(self, page, grant=None):
        return local.earlier(self.root, grant, *self.args, page, lambda: True)

    def to_project(self):
        self.assertEqual(self.native(**self.prepare(self.row(self.key), self.grant))["projectID"], self.grant)

    def context(self):
        with self.store.tx() as db:
            row = tasks.load(db, self.key, "workbench", local=True)
            return desktop_ops.messages(db, row), db.total_changes

    def mutate(self, cid, **fields):
        with self.store.tx() as db:
            row = tasks.load(db, cid, "workbench", local=True)
            row.update(fields)
            tasks.save(db, row)

    def test_pages_never_extend_context(self):
        before = self.context()
        self.assertEqual(before[1], 0)
        self.assertEqual(len(before[0]), 16)
        self.assertEqual(before[0][0]["content"], "第18轮")
        for page, start, end, more in ((1, 10, 18, True), (2, 2, 10, True), (3, 0, 2, False)):
            rows, older, _ = self.earlier(page)
            self.assertEqual(older, more)
            self.assertEqual([r["prompt"] for r in rows], [f"第{i}轮" for i in range(start, end)])
            self.assertTrue(all(set(row) == {"id", "prompt", "answer", "partial"} for row in rows))
        self.assertEqual(before, self.context())
        self.assertEqual(
            self.info["history"], self.native(action="compose", mode="read", task=self.key)["history"]
        )

    def test_old_copy_full_turn_and_search(self):
        row = self.earlier(2)[0][3]
        self.assertTrue(row["partial"])
        self.assertEqual(len(row["answer"]), 4096)
        text = local.message(self.root, None, self.key, row["id"], "answer")
        self.assertEqual(text, self.native(action="compose", mode="read", task=row["id"])["answer"])
        start, end, _ = message_menu.code_blocks(text)[0]
        self.assertEqual(text[start:end], "  print(42)\n")
        turns, _, hits = local.search(self.root, None, self.key, "print(42)", lambda: True)
        self.assertEqual(turns[hits[0][0]]["id"], row["id"])

    def test_refuse_changed_origin_and_cancel(self):
        for key in (1, 2, 3):
            args = list(self.args)
            args[key] = uid() if key != 3 else self.recent[::-1]
            with self.assertRaises(Reject):
                local.earlier(self.root, None, *args, 1, lambda: True)
        for page in (True, 0, 4, 512, -1):
            with self.assertRaises(Reject):
                self.earlier(page)
        with self.assertRaises(Reject):
            local.earlier(self.root, None, *self.args, 1, lambda: False)

    def test_wrong_project_and_revocation(self):
        self.to_project()
        for grant in (None, self.second):
            with self.assertRaises(Reject):
                self.earlier(2, grant)
        row = self.earlier(2, self.grant)[0][0]
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.earlier(2, self.grant)
        with self.assertRaises(Reject):
            local.message(self.root, self.grant, self.key, row["id"], "prompt")

    def test_root_replaced(self):
        self.to_project()
        self.root_folder = self.base / "project"
        self.root_folder.rename(self.base / "moved")
        self.root_folder.mkdir()
        with self.assertRaises(Reject):
            self.earlier(1, self.grant)

    def test_broken_old_chain(self):
        rows = self.earlier(2)[0]
        old = rows[7]["id"]
        self.mutate(old, nextTask=self.key)
        with self.assertRaises(Reject):
            self.earlier(2)
        with self.assertRaises(Reject):
            local.message(self.root, None, self.key, rows[1]["id"], "prompt")

    def test_foreign_origin(self):
        self.mutate(self.earlier(1)[0][0]["id"], grantPeer="other")
        with self.assertRaises(Reject):
            self.earlier(1)

    def panel(self):
        w = SimpleNamespace(
            closed=False,
            page="task",
            reader=SimpleNamespace(origin=None),
            busy=False,
            project=None,
            task=self.key,
            generation=1,
            root=self.root,
            snapshot=self.info,
            feed=Mock(),
            remember=Mock(),
            positions={self.key: 39},
            select=Mock(),
        )
        self.queue = []
        w.async_call = lambda work, done: self.queue.append((work, done))
        ui = Mock()
        ui.tr = lambda en, zh: en
        ui.box.side_effect = lambda *a, **kw: Mock()
        ui.button.side_effect = lambda name, fn, *a, **kw: SimpleNamespace(
            title=name, click=fn, set_sensitive=Mock(), set_visible=Mock()
        )
        ui.scroll.return_value.get_vadjustment().get_upper.return_value = 1600
        ui.scroll.return_value.get_vadjustment().get_value.return_value = 0
        ui.scroll.return_value.get_vadjustment().get_page_size.return_value = 722
        w.feed.get_vadjustment().get_upper.return_value = 1200
        w.feed.get_vadjustment().get_page_size.return_value = 722
        rows = []
        assist = patch.object(
            history_panel, "add_turn", side_effect=lambda w, ui, box, row, fn: rows.append((row, fn))
        )
        assist.start()
        self.addCleanup(assist.stop)
        panel = history_panel.Earlier(w, ui)
        self.panel_instance = panel
        return panel, rows

    def finish(self):
        work, done = self.queue.pop(0)
        done(work())
        self.frames()

    def frames(self):
        panel = self.panel_instance
        if panel.restore.pending:
            widget, _ = panel.restore.pending
            tick = widget.add_tick_callback.call_args.args[0]
            for _ in range(6):
                if not tick(widget, None):
                    break
            self.assertFalse(panel.restore.pending)

    def test_layout_then_manual_scroll_fences(self):
        view = Mock()
        adj = view.get_vadjustment.return_value
        adj.get_upper.return_value = 722
        adj.get_page_size.return_value = 722
        restore = history_panel.ScrollRestore(Mock(), view)
        restore.schedule(view, lambda: True, 123)
        tick = view.add_tick_callback.call_args.args[0]
        for _ in range(3):
            self.assertTrue(tick(view, None))
        adj.set_value.assert_not_called()
        adj.get_upper.return_value = 964
        self.assertFalse(tick(view, None))
        adj.set_value.assert_called_once_with(123)
        adj.set_value.reset_mock()
        restore.schedule(view, lambda: True, 123)
        restore.cancel()
        view.remove_tick_callback.assert_called_once()
        self.assertIsNone(restore.pending)
        restore.schedule(view, lambda: False, 123)
        self.assertFalse(view.add_tick_callback.call_args.args[0](view, None))
        adj.set_value.assert_not_called()
        restore.schedule(view, lambda: True, 123)
        restore.unmapped(view)
        self.assertIsNone(restore.pending)

    def test_position_search_and_latest(self):
        p, rows = self.panel()
        p.sync()
        self.assertEqual(p.start.title, "Load Earlier Messages")
        p.start.click()
        self.finish()
        p.older.click()
        self.finish()
        self.assertEqual(p.page, 2)
        adj = p.scroll.get_vadjustment()
        adj.get_value.return_value = 102
        p.remember()
        p.w.reader.origin = True
        p.sync()
        self.assertIsNone(p.origin)
        p.w.reader.origin = None
        p.sync()
        self.finish()
        adj.set_value.assert_called_with(102)
        self.assertEqual(rows[-8][0]["prompt"], "第2轮")
        p.newer.click()
        self.finish()
        self.assertEqual(p.page, 1)
        p.latest()
        self.assertIsNone(p.origin)
        self.assertFalse(p.saved)
        self.frames()
        current = p.w.feed.get_vadjustment()
        current.set_value.assert_called_once_with(current.get_upper())

    def test_restore_after_next_and_previous(self):
        p, _ = self.panel()
        p.open()
        self.finish()
        adj = p.scroll.get_vadjustment()
        adj.get_value.return_value = 222
        p.older.click()
        self.finish()
        adj.get_value.return_value = 89
        p.newer.click()
        self.finish()
        adj.set_value.assert_called_with(222)

    def test_latest_selects_only_same_thread_and_project(self):
        p, _ = self.panel()
        p.open()
        self.finish()
        current = uid()
        p.w.snapshot["nextTask"] = current
        p.w.state = {
            "tasks": [
                dict(id=uid(), projectID=self.grant, thread=self.info["thread"]),
                dict(id=uid(), projectID=None, thread=uid()),
                dict(id=current, projectID=None, thread=self.info["thread"]),
            ]
        }
        p.scroll.get_vadjustment().get_value.return_value = 137
        self.assertTrue(p.remember())
        origin, result, token = p.origin, p.result, p.cancel
        p.w.composing = True
        p.newer.click()  # First page uses the same path as Latest message.
        p.w.select.assert_not_called()
        self.assertEqual((p.origin, p.page), (origin, 1))
        self.assertIs(p.result, result)
        self.assertFalse(token.is_set())
        self.assertEqual(p.saved[origin[:2]], (1, 137))
        self.assertEqual(p.w.positions[self.key], 39)

        p.w.composing = False
        p.w.select.assert_not_called()
        p.latest()
        self.assertIsNone(p.origin)
        self.assertNotIn(origin[:2], p.saved)
        p.w.select.assert_called_once_with(None, current)

    def test_review_invalidates_during_preedit(self):
        p, _ = self.panel()
        p.open()
        self.finish()
        self.assertTrue(p.remember())
        target = uid()
        p.w.snapshot["nextTask"] = target
        p.w.state = {"tasks": [dict(id=target, projectID=None, thread=self.info["thread"])]}
        p.w.composing = True
        _, deliver = p.review()
        deliver(None)  # A failed recheck must still clear the old page.
        self.assertIsNone(p.origin)
        self.assertIsNone(p.result)
        self.assertFalse(p.saved)
        p.w.select.assert_not_called()

    def test_invalidation_and_late_callbacks(self):
        p, rows = self.panel()
        p.open()
        p.w.generation += 1
        self.finish()
        self.assertFalse(rows)
        p.sync()
        p.open()
        self.finish()
        work, done = p.review()
        self.mutate(rows[-1][0]["id"], output="changed")
        done(work())
        self.assertIsNone(p.origin)
        self.assertIsNone(p.result)
        rows[-1][1](rows[-1][0]["id"])
        self.assertFalse(self.queue)

    def test_late_full_turn_during_project_preedit(self):
        import desktop
        import workbench

        self.to_project()
        self.info = self.native(action="compose", mode="read", task=self.key)
        self.assertTrue(self.info["canAttach"])
        with self.store.tx() as db:
            item, _ = desktop_ops.read_attachment(desktop_ops.binding(self.store, db, self.grant), "read.txt")
        before = workbench.draft(self.store, self.grant, self.key)
        saved = desktop.attachment_selection.commit(
            self.root, self.grant, dict(before, content="原稿保留", cursor=1, anchor=4), None, [item]
        )
        p, rows = self.panel()
        w = p.w
        w.project, w.edit, w.files = self.grant, saved, [item]
        w.mode, w.task_mode, w.persisted_operation = saved["mode"], saved["taskMode"], saved["operationID"]
        w.copy_guard = w.temp = w.draft_editor = w.home_selection = w.saved_selection = None
        w.win, w.buf = Mock(), Mock()
        w.win.is_active.return_value = False
        w.buf.get_has_selection.return_value = True
        w.buf.get_iter_at_mark.side_effect = lambda mark: mark
        w.buf.get_insert.return_value.get_offset.return_value = 1
        w.buf.get_selection_bound.return_value.get_offset.return_value = 4
        w.contents = Mock(return_value=saved["content"])
        w.enable, w.submit, w._switch = Mock(), Mock(), Mock()
        w.composing = False
        for name in ("select", "draft_values", "remember_draft_selection"):
            setattr(w, name, getattr(desktop.Window, name).__get__(w))
        w.flush = Mock(wraps=desktop.Window.flush.__get__(w))

        p.open()
        self.finish()
        p.older.click()
        self.finish()
        row, open_turn = next(entry for entry in rows if entry[0]["partial"])
        open_turn(row["id"])
        desktop.Window.preedit(w, None, "ni")
        desktop.Window.draft_window_focus(w)
        self.assertEqual(w.home_selection, (1, saved["operationID"], 1, 4))
        w.win.is_active.return_value = True
        desktop.Window.draft_window_focus(w)
        self.finish()
        w.flush.assert_not_called()
        w._switch.assert_not_called()
        self.assertTrue(w.composing)
        w.select(self.grant, row["id"])  # The same guard also covers a direct task selection.
        w.flush.assert_not_called()
        w._switch.assert_not_called()
        keys = SimpleNamespace(KEY_Return=65293, KEY_KP_Enter=65421, KEY_Escape=65307,
                               ModifierType=SimpleNamespace(CONTROL_MASK=4))
        with patch.object(desktop, "gdk", keys, create=True), patch.object(
            desktop, "gtk", SimpleNamespace(accelerator_get_default_mod_mask=lambda: 4), create=True
        ):
            for key, mods in ((keys.KEY_Return, 0), (keys.KEY_Return, 4), (keys.KEY_KP_Enter, 4), (keys.KEY_Escape, 0)):
                self.assertFalse(desktop.Window.key(w, None, key, 0, mods))
        w.submit.assert_not_called()
        self.assertEqual(w.draft_values(), saved)
        self.assertEqual(workbench.draft(self.store, self.grant, self.key), saved)

        desktop.Window.preedit(w, None, "")
        self.assertFalse(self.queue)
        w._switch.assert_not_called()
        again = next(fn for turn, fn in reversed(rows) if turn["id"] == row["id"])
        again(row["id"])
        self.finish()
        w.flush.assert_called_once_with()
        w._switch.assert_called_once_with(self.grant, row["id"], True)

    def test_read_full_and_ignore_after_return(self):
        p, rows = self.panel()
        p.open()
        self.finish()
        p.older.click()
        self.finish()
        row, open_turn = next(entry for entry in rows if entry[0]["partial"])
        open_turn(row["id"])
        self.finish()
        p.w.select.assert_called_once_with(None, row["id"], history=True)
        p.latest()
        open_turn(row["id"])
        self.assertFalse(self.queue)


if __name__ == "__main__":
    unittest.main()
