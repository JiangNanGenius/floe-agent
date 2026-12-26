#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Only synthetic state roots. Pass --gtk on a Linux GTK4 test display."""

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
import desktop as desk
import desktop_preferences as prefs
import tasks
import workbench as wb
from store import Reject, Store, uid

gtk_probe = "--gtk" in sys.argv
if gtk_probe:
    sys.argv.remove("--gtk")
if len(sys.argv) > 1 and Path(sys.argv[1]).is_dir():
    sys.argv.pop(1)


class Preferences(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "state"
        self.root.mkdir(mode=0o700)
        self.file = self.root / "desktop-preferences.json"
        self.start = prefs.load(self.root)
        self.lib = self.root / "creative"

    def test_first_run_and_cli(self):
        self.assertEqual(self.start, dict(mode="agent", theme="system", language="system"))
        self.assertEqual(prefs.language(self.start, None, "zh_TW"), "zh")
        self.assertEqual(prefs.language(self.start, None, "fr_FR"), "en")
        self.assertTrue(prefs.theme(self.start, None, True))
        self.assertFalse(self.file.exists())
        for key, value in (("mode", "plan"), ("language", "zh"), ("theme", "dark")):
            prefs.save(self.root, prefs.load(self.root), key, value)
        saved = prefs.load(self.root)
        self.assertEqual(saved, dict(mode="plan", language="zh", theme="dark"))
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(prefs.language(saved, "en", "zh_CN"), "en")
        self.assertEqual(prefs.language(saved, None, "en_GB"), "zh")
        self.assertFalse(prefs.theme(saved, "light", True))
        self.assertTrue(prefs.theme(saved, None, False))
        self.assertEqual(prefs.load(self.root), saved)

    def test_partial_and_concurrent(self):
        self.file.write_text('{"language":"en"}')
        self.file.chmod(0o600)
        self.assertEqual(prefs.load(self.root), dict(self.start, language="en"))
        prefs.save(self.root, self.start, "theme", "dark")
        prefs.save(self.root, self.start, "mode", "plan")
        with self.assertRaises(Reject):
            prefs.save(self.root, self.start, "mode", "chat")
        self.assertEqual(prefs.load(self.root), dict(mode="plan", theme="dark", language="en"))

    def test_write_error(self):
        previous = prefs.save(self.root, self.start, "language", "zh")
        original = self.file.read_bytes()
        for method in ("fsync", "replace"):
            with patch.object(os, method, side_effect=OSError()), self.assertRaises(OSError):
                prefs.save(self.root, previous, "language", "en")
            self.assertEqual(self.file.read_bytes(), original)
            self.assertEqual(list(self.root.iterdir()), [self.file])

    def test_invalid_preserved(self):
        for raw in (b'{', b'"x"', b'{"theme":"dark","theme":"light"}', b'{"mode":[]}',
                    b'{"future":1}', b'{"language":"xx"}', b' ' * 4097):
            self.file.write_bytes(raw)
            self.file.chmod(0o600)
            self.assertEqual(prefs.load(self.root), self.start)
            with self.assertRaises((Reject, ValueError)):
                prefs.save(self.root, self.start, "mode", "chat")
            self.assertEqual(self.file.read_bytes(), raw)

    def test_nonprivate_and_links(self):
        other = self.root.parent / "outside"
        other.write_bytes(b'{"mode":"chat"}')
        other.chmod(0o600)
        self.file.symlink_to(other)
        self.assertEqual(prefs.load(self.root), self.start)
        with self.assertRaises(Reject):
            prefs.save(self.root, self.start, "mode", "plan")
        self.assertEqual(other.read_bytes(), b'{"mode":"chat"}')
        alias = other.with_suffix(".alias")
        alias.symlink_to(self.root, target_is_directory=True)
        for directory in (alias, self.root):
            if directory == self.root:
                directory.chmod(0o755)
            with self.assertRaises(Reject):
                prefs.save(directory, self.start, "mode", "chat")
            with self.assertRaises(Reject):
                prefs.usage(directory)

    def test_usage_refresh_stat_only(self):
        self.lib.mkdir(mode=0o700)
        for folder, name in ((self.root, "devices.sqlite3"), (self.lib, "boards.sqlite")):
            for length, suffix in enumerate(("", "-wal", "-shm", "-journal"), 1):
                (folder / (name + suffix)).write_bytes(b"x" * length)
        (self.root / "unrelated").write_bytes(b"x" * 9999)
        prefs.save(self.root, self.start, "theme", "dark")
        expected = dict(database=10, creative=10, preferences=self.file.stat().st_size)
        original = os.open
        def directories(name, flags, *args, **kwargs):
            self.assertTrue(flags & os.O_DIRECTORY)
            self.assertIn(name, (self.root, "creative"))
            return original(name, flags, *args, **kwargs)
        with patch.object(os, "open", directories), patch.object(os, "scandir", side_effect=AssertionError):
            self.assertEqual(prefs.usage(self.root), (expected, False))
        (self.lib / "boards.sqlite").write_bytes(b"x" * 101)
        self.assertEqual(prefs.usage(self.root)[0]["creative"], 110)
        self.assertEqual(prefs._size(1048576), "1.0 MiB")

    def test_storage_ignores_unsafe(self):
        self.lib.symlink_to(self.root.parent, target_is_directory=True)
        (self.root.parent / "boards.sqlite").write_bytes(b"unrelated")
        os.link(self.root.parent / "boards.sqlite", self.root / "devices.sqlite3")
        (self.root / "devices.sqlite3-wal").symlink_to(self.root.parent / "boards.sqlite")
        self.assertEqual(prefs.usage(self.root), (dict(creative=0, database=0, preferences=0), True))

    def window(self):
        w = desk.Window.__new__(desk.Window)
        w.root = self.root
        w.overrides = {}
        w.project = w.task = w.saved_selection = w.home_selection = w.temp = None
        w.dark = w.busy = False
        w.mode_names = dict(agent="Agent", chat="Chat", plan="Plan")
        w.state = dict(taskModes=list(w.mode_names), ordinaryTasks=True)
        w.preferences = prefs.load(self.root)
        w.buf = Mock()
        w.buf.get_bounds.return_value = (0, 0)
        w.buf.get_text.return_value = ""
        w.buf.get_iter_at_mark.return_value.get_offset.return_value = 0
        w.banner = Mock()
        return w

    def test_real_home_draft(self):
        store = Store(self.root, init=True)
        prefs.save(self.root, self.start, "mode", "chat")
        w = self.window()
        w.load_draft()
        self.assertEqual(w.task_mode, "chat")
        self.assertTrue(w.flush())
        self.assertIsNone(wb.draft(store, None, None)["revision"])
        w.buf.get_text.return_value = "草稿"
        w.edit["operationID"] = uid()
        self.assertTrue(w.flush())
        prefs.save(self.root, w.preferences, "mode", "plan")
        restored = self.window()
        restored.load_draft()
        self.assertEqual((restored.task_mode, restored.edit["content"]), ("chat", "草稿"))
        self.assertTrue(restored.flush())
        reopened = self.window()
        reopened.load_draft()
        self.assertEqual((reopened.task_mode, reopened.edit["content"]), ("chat", ""))

    def test_nonempty_and_unsupported(self):
        w = self.window()
        row = wb.draft(Store(self.root, init=True), None, None)
        setting = dict(self.start, mode="plan")
        for change in (dict(content=" "), dict(anchor=1), dict(cursor=2), dict(files=["x"]),
                       dict(legacy=uid()), dict(revision=uid()), dict(mode="guide")):
            self.assertEqual(prefs.draft_mode(dict(row, **change), None, w.task_modes(), setting), "agent")
        w.preferences = setting
        w.state.pop("taskModes")
        w.load_draft()
        self.assertEqual(w.task_mode, "plan")
        w.buf.get_text.return_value = "x"
        w.send, w.hint, w.snapshot, w.composing = Mock(), Mock(), None, False
        w.message_size_hint = Mock()
        w.enable()
        w.send.set_sensitive.assert_called_once_with(False)

    def test_project_files_legacy_task_and_revoke(self):
        store = Store(self.root, init=True)
        project = self.root.parent / "project"
        project.mkdir()
        cid, pid = uid(), uid()
        with store.tx() as db:
            store.update(db, executor=True)
            grant = store.grant(db, wb.LOCAL, pid, "QA", project, True, False, workbench=True)
            tasks.save(db, dict(id=cid, version=0, phase="completed", project=pid, grant=grant, run=uid(),
                               localOnly=True, workbench=True, peer=wb.LOCAL, grantPeer=wb.LOCAL, taskMode="chat"))
        w = self.window()
        w.project, w.preferences["mode"] = grant, "plan"
        w.load_draft()
        self.assertEqual(w.task_mode, "plan")
        with store.tx() as db:
            wb._put(db, grant, wb.FILES, dict(files=["sample.txt"]))
        w.load_draft()
        self.assertEqual((w.task_mode, w.files), ("agent", ["sample.txt"]))
        with store.tx() as db:
            wb._remove(db, grant, wb.FILES)
            wb._put(db, grant, "", dict(content="old", cursor=3, anchor=0, operationID=uid(), taskMode="chat"))
        w.load_draft()
        self.assertTrue(w.edit["legacy"])
        self.assertEqual(w.task_mode, "agent")
        wb.draft(store, grant, None, restore=w.edit)
        w.load_draft()
        self.assertEqual((w.task_mode, w.edit["content"]), ("chat", "old"))
        w.task = cid
        w.load_draft()
        self.assertEqual(w.task_mode, "chat")
        with store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (grant,))
        w.load_draft()
        self.assertIsNone(w.edit)

    def controls(self):
        # Drive the module's real callbacks without a display or a daemon.
        controls, queued, buttons = {}, [], {}
        ui = Mock()
        ui.tr = lambda en, cn: cn
        def make(*args, **kwargs):
            widget = Mock()
            widget.events = {}
            widget.connect.side_effect = lambda name, cb: widget.events.update({name: cb})
            widget.update_property.side_effect = lambda props, names: controls.update({names[0]: widget})
            widget.get_active.return_value = kwargs.get("active", False)
            def bind(prop):
                def update(value):
                    getter = getattr(widget, "get_" + prop)
                    if getter.return_value != value:
                        getter.return_value = value
                        event = widget.events.get("notify::" + prop)
                        if event:
                            event(widget, None)
                getattr(widget, "set_" + prop).side_effect = update
            for key in ("selected", "active", "text", "visible"):
                bind(key)
            return widget
        ui.gtk.Switch.side_effect = make
        ui.gtk.DropDown.new_from_strings.side_effect = make
        ui.label.side_effect = make
        ui.button.side_effect = lambda title, fn, *_: Mock(side_effect=buttons.setdefault(title, fn))
        w = self.window()
        w.async_call = lambda work, done: queued.append((work, done))
        w.theme = Mock()
        w.page = "task"
        w.flush = Mock(return_value=True)
        w.show_center = Mock(side_effect=lambda: setattr(w, "page", "center"))
        w.filter_center = Mock()
        dialog, general, storage = make(), make(), make()
        dialog.get_visible.return_value = True
        storage.get_mapped.return_value = False
        prefs.mount(w, ui, dialog, general, storage)
        return w, dialog, storage, controls, buttons, queued

    def test_controls_and_rollback(self):
        w, dialog, _, controls, _, queued = self.controls()
        self.assertEqual(queued, [])
        w.task_mode = "agent"
        controls["深色外观"].set_active(True)
        self.assertTrue(dialog.events["close-request"]())
        self.assertFalse(w.dark)
        work, done = queued.pop()
        done(work())
        w.theme.assert_called_once_with()
        self.assertTrue(w.dark)
        self.assertFalse(dialog.events["close-request"]())
        controls["新任务默认模式"].set_selected(1)
        work, done = queued.pop()
        done(work())
        self.assertEqual((w.task_mode, w.preferences["mode"]), ("agent", "chat"))
        controls["语言（重启生效）"].set_selected(2)
        work, done = queued.pop()
        done(work())
        self.assertEqual(prefs.load(self.root)["language"], "en")
        controls["深色外观"].set_active(False)
        _, done = queued.pop()
        done(None)
        self.assertTrue(controls["深色外观"].get_active())
        self.assertTrue(w.dark)
        controls["新任务默认模式"].set_selected(2)
        _, done = queued.pop()
        done(None)
        self.assertEqual(controls["新任务默认模式"].get_selected(), 1)
        self.assertEqual(w.preferences, prefs.load(self.root))
        self.assertEqual(queued, [])

    def test_mode_lost_during_edit(self):
        w, _, _, controls, _, queued = self.controls()
        w.state["taskModes"] = ["agent"]
        controls["新任务默认模式"].set_selected(2)
        self.assertEqual(controls["新任务默认模式"].get_selected(), 0)
        self.assertEqual(queued, [])
        self.assertFalse(self.file.exists())

    def test_archive_guards_and_navigation(self):
        w, dialog, _, _, buttons, _ = self.controls()
        w.temp = object()
        buttons["已归档任务"]()
        w.temp, w.busy = None, True
        buttons["已归档任务"]()
        w.busy = False
        w.flush.return_value = False
        buttons["已归档任务"]()
        w.show_center.assert_not_called()
        dialog.close.assert_not_called()
        w.flush.return_value = True
        buttons["已归档任务"]()
        w.show_center.assert_called_once_with()
        w.filter_center.assert_called_once_with(True)
        dialog.close.assert_called_once_with()

    def test_storage_late_result(self):
        _, dialog, storage, controls, buttons, queued = self.controls()
        storage.get_mapped.return_value = True
        storage.events["map"]()
        older, old_done = queued.pop()
        old = older()
        (self.root / "devices.sqlite3").write_bytes(b"test")
        storage.events["map"]()
        work, done = queued.pop()
        done(work())
        old_done(old)
        self.assertEqual(controls["合计"].get_text(), "4 B")
        buttons["刷新"]()
        work, done = queued.pop()
        dialog.get_visible.return_value = False
        done(work())
        self.assertEqual(controls["合计"].get_text(), "—")

    @unittest.skipUnless(gtk_probe, "Use --gtk on a GTK4 test display")
    def test_real_gtk_mount(self):
        import gi
        gi.require_version("Gtk", "4.0")
        from gi.repository import Gtk, Pango
        Gtk.init()
        for chinese in (False, True):
            desk.gtk, desk.pango, desk.zh = Gtk, Pango, chinese
            w = self.window()
            w.theme = Mock()
            w.async_call = lambda work, done: done(work())
            dialog = Gtk.Window(default_width=340)
            body, general, storage = desk.box(True), desk.box(True), desk.box(True)
            body.append(general)
            body.append(storage)
            dialog.set_child(body)
            try:
                prefs.mount(w, desk, dialog, general, storage)
                dialog.present()
                self.assertTrue(storage.get_mapped())
                first = general.get_first_child()
                switch = first.get_last_child()
                switch.set_active(not w.dark)
                self.assertEqual(w.dark, switch.get_active())
                self.assertEqual(prefs.load(self.root)["theme"], "dark" if w.dark else "light")
                mode = first.get_next_sibling().get_next_sibling().get_last_child()
                mode.set_selected(2 if chinese else 1)
                self.assertEqual(prefs.load(self.root)["mode"], "plan" if chinese else "chat")
                self.assertEqual(first.get_first_child().get_text(), desk.tr("Dark appearance", "深色外观"))
            finally:
                dialog.destroy()


if __name__ == "__main__":
    unittest.main()
