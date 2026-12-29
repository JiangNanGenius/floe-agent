#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Pane-local folder navigation. Mock GTK to probe obsolete callbacks and scope boundaries."""

from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
import attachment_selection
import history_panel
import transfer_panel
from library_panel import Files, Library, parent_shortcut


class Navigation(unittest.TestCase):
    def setUp(self):
        self.w = w = Mock()
        w.state = {"projects": [dict(id=x, files=True, name="Lab") for x in ("a", "b")]}
        w.project, w.task, w.page = "a", None, "files"
        w.closed = w.temp = False
        w.inspector.allowed.return_value = True
        w.win.get_focus.return_value.is_ancestor.return_value = True
        self.ui = ui = Mock()
        ui.gdk.KEY_Up, ui.gdk.KEY_KP_Up = 1, 2
        ui.gdk.ModifierType.ALT_MASK = 8
        ui.gtk.accelerator_get_default_mod_mask.return_value = 15
        self.p = p = Files(w, ui)
        p.project, p.owner, p.folder = "a", ("a", None), "one/two"
        p.page.get_mapped.return_value = True
        p.open = Mock()
        p.reload = Mock()

    def key(self, mods=8, key=1):
        return self.p.key(None, key, 0, mods)

    def test_picker_and_file_pane_share_parent_shortcut(self):
        gdk = self.ui.gdk
        for key in (gdk.KEY_Up, gdk.KEY_KP_Up):
            self.assertTrue(parent_shortcut(gdk, key, 8))
            for other in (0, 4, 9, 12):
                self.assertFalse(parent_shortcut(gdk, key, other))
        self.assertFalse(parent_shortcut(gdk, 3, 8))

    def test_create_folder_key_only_on_active_listing(self):
        w, ui = self.w, self.ui
        ui.gdk.KEY_n, ui.gdk.KEY_N = 110, 78
        ui.gdk.ModifierType.CONTROL_MASK, ui.gdk.ModifierType.SHIFT_MASK = 4, 1
        w.project_name = lambda row: row["name"]
        w.generation, w.edit = 1, None
        ui.tr = lambda en, zh: en
        ui.button.side_effect = lambda *a, **kw: Mock()
        for fixed in (False, True):
            w.page, w.inspector_open = ("task" if fixed else "files"), fixed
            p = Files(w, ui, fixed=fixed)
            focus = w.win.get_focus.return_value
            focus.is_ancestor.side_effect = lambda parent: parent == p.page
            p.activate("a")
            self.assertFalse(p.key(None, 78, 0, 5))
            p.filter.get_text.return_value = ""
            w.async_call.call_args.args[1](dict(entries=[], limited=False, newFolder=("a", "", (4, 9, 20))))
            button = p.new_folder
            for key in (78, 110):
                self.assertTrue(p.key(None, key, 0, 5))
                button.emit.assert_called_once_with("clicked")
                button.emit.reset_mock()
            for mods in (0, 1, 4, 13):
                self.assertFalse(p.key(None, 78, 0, mods))
            focus.is_ancestor.side_effect = lambda parent: parent in (p.filter, p.page)
            self.assertFalse(p.key(None, 78, 0, 5))
            focus.is_ancestor.side_effect = lambda parent: parent == p.page
            p.preedit = True
            self.assertFalse(p.key(None, 78, 0, 5))
            p.preedit = False
            p.reset()
            self.assertFalse(p.key(None, 78, 0, 5))
            button.emit.assert_not_called()

    def transfer_dialog(self):
        w, ui, panel = self.w, self.ui, self.p
        panel.projects = panel.permitted()
        w.project_name = lambda row: row["name"]
        dialog = Mock()
        dialog.get_focus.return_value = None
        w.modal.return_value = dialog, Mock()
        ui.box.side_effect = lambda *args, **kw: Mock()
        ui.tr = lambda en, zh: en
        self.buttons = {}

        def button(title, callback, *args, **kw):
            item = Mock()
            self.buttons[title] = item
            item.grab_focus.side_effect = lambda: setattr(dialog.get_focus, "return_value", item)
            return item

        ui.button.side_effect = button
        ui.gtk.Entry.return_value.get_text.return_value = "note.txt"
        ui.gtk.EventControllerKey.return_value = Mock()
        transfer_panel.show(panel, "a", "one/two/note.txt", {}, lambda: True)
        key = ui.gtk.EventControllerKey.return_value.connect.call_args.args[1]
        listing = ui.clear.call_args_list[0].args[0]
        row = Mock()
        row.is_ancestor.side_effect = lambda parent: parent == listing
        dialog.get_focus.return_value = row
        return dialog, key

    def test_move_destination_parent_restores_child_not_filename(self):
        dialog, key = self.transfer_dialog()
        first = self.w.async_call.call_args.args[1]
        self.assertTrue(key(None, 1, 0, 8))
        load, finish = self.w.async_call.call_args.args
        load()
        self.w.call.assert_called_once_with(action="compose", mode="files", projectID="a", folder="one")
        finish(dict(entries=[dict(name="two", folder=True)], limited=False))
        self.assertIs(dialog.get_focus(), self.buttons["two"])
        first(dict(entries=[dict(name="late", folder=True)], limited=False))
        self.assertNotIn("late", self.buttons)
        self.ui.gtk.Entry.return_value.set_text.assert_not_called()
        self.p.open.assert_not_called()

    def test_move_destination_never_takes_focus_from_filename(self):
        dialog, key = self.transfer_dialog()
        self.assertFalse(key(None, 1, 0, 9))
        self.assertTrue(key(None, 2, 0, 8))
        entry = self.ui.gtk.Entry.return_value
        entry.is_ancestor.return_value = False
        dialog.get_focus.return_value = entry
        self.w.async_call.call_args.args[1](dict(entries=[dict(name="two", folder=True)], limited=False))
        self.assertIs(dialog.get_focus(), entry)
        self.assertFalse(key(None, 1, 0, 8))
        self.assertEqual(self.w.async_call.call_count, 2)

    def test_ancestor_and_keyboard_focus(self):
        for source, target in (("one/two", "one"), ("one", "")):
            self.p.folder = source
            self.assertTrue(self.key())
            self.p.open.assert_called_with("a", target, None)
        self.assertEqual(self.p.reload.grab_focus.call_count, 2)
        self.p.folder = ""
        self.assertFalse(self.key())
        self.assertEqual(self.p.open.call_count, 2)

    def test_select_visible_rows_and_cancel_without_stealing_filter_keys(self):
        w, ui, p = self.w, self.ui, self.p
        ui.gdk.KEY_a, ui.gdk.KEY_A, ui.gdk.KEY_Escape = 97, 65, 65307
        ui.gdk.ModifierType.CONTROL_MASK = 4
        ui.box.side_effect = lambda *a, **kw: Mock()
        ui.button.side_effect = lambda *a, **kw: Mock()
        w.edit = {"project": "a", "task": None, "operationID": "draft"}
        w.goals.creating = w.busy = w.composing = False
        w.files = []
        p.batch = batch = attachment_selection.Selection(w, ui, ("a",), Mock(), lambda: True, Mock())
        for path in ("first", "hidden", "second"):
            line, mark = Mock(), Mock()
            line.get_visible.return_value = path != "hidden"
            mark.get_active.return_value = False
            mark.set_active.side_effect = lambda value, m=mark: setattr(m.get_active, "return_value", value)
            batch.rows[path] = line, mark
        row = batch.rows["first"][0]
        focus = w.win.get_focus.return_value
        focus.is_ancestor.side_effect = lambda outer: outer == row
        self.assertTrue(self.key(4, 97))
        self.assertEqual(batch.paths(), ["first", "second"])
        batch.rows["hidden"][1].set_active.assert_not_called()
        self.assertTrue(self.key(4, 65))
        w.async_call.assert_called_once()
        late = w.async_call.call_args.args[1]
        focus.is_ancestor.side_effect = lambda outer: False
        self.assertFalse(self.key(0, 65307))
        self.assertFalse(self.key(4, 97))
        self.assertTrue(batch.selecting)
        focus.is_ancestor.side_effect = lambda outer: outer == row
        self.assertFalse(self.key(5, 97))
        self.assertTrue(self.key(0, 65307))
        self.assertFalse(batch.selecting)
        self.assertEqual(batch.paths(), [])
        row.get_last_child().grab_focus.assert_called_once()
        late([{"size": 2}])
        batch.add.append.assert_not_called()
        self.assertFalse(self.key(0, 65307))
        p.preedit = True
        self.assertFalse(self.key(4, 97))
        p.preedit = False
        w.state["projects"][0]["files"] = False
        self.assertFalse(self.key(4, 97))
        self.assertFalse(batch.selecting)

    def committed_attachment(self, fixed=False):
        w, ui = self.w, self.ui
        w.task, w.generation, w.files = "task", 5, []
        w.edit = dict(project="a", task="task", run="run", operationID="old")
        w.snapshot = dict(id="task", projectID="a", run="run", follow=True, canAttach=True)
        w.goals.creating = w.busy = w.composing = False
        w.saved_selection = ("old", 1, 1)
        w.project_name = lambda row: row["name"]
        ui.tr = lambda en, zh: en
        ui.button.side_effect = lambda *a, **kw: Mock()
        w.page, w.inspector_open = ("task" if fixed else "files"), fixed
        panel = Files(w, ui, fixed=fixed)
        panel.activate("a")
        w.async_call.call_args.args[1](dict(entries=[], limited=False, selection=("a", "", (), {"file.txt": ()})))
        w.edit = dict(w.edit, operationID="added", cursor=4, anchor=1)
        return panel.batch.done

    def test_selected_files_restore_committed_range_before_return(self):
        w = self.w
        done = self.committed_attachment()

        def navigate(page):
            self.assertEqual(w.saved_selection, ("added", 4, 1))
            w.page = page

        w.navigate.side_effect = navigate
        done()
        w.navigate.assert_called_once_with("task")
        w.input.grab_focus.assert_called_once()

    def test_selected_files_close_inspector_in_place(self):
        w = self.w
        done = self.committed_attachment(fixed=True)
        w.close_inspector.side_effect = lambda: setattr(w, "inspector_open", False)
        done()
        w.close_inspector.assert_called_once()
        w.navigate.assert_not_called()
        w.input.grab_focus.assert_called_once()

    def test_picker_uses_its_own_focus_for_selection_keys(self):
        w, ui = self.w, self.ui
        ui.gdk.KEY_a, ui.gdk.KEY_A, ui.gdk.KEY_Escape = 97, 65, 65307
        ui.gdk.ModifierType.CONTROL_MASK = 4
        w.edit = dict(project="a", task=None, operationID="draft")
        w.goals.creating = w.busy = w.composing = False
        w.files = []
        batch = attachment_selection.Selection(w, ui, ("a",), Mock(), lambda: True, Mock())
        line, mark, dialog = Mock(), Mock(), Mock()
        batch.rows["visible"] = line, mark
        mark.get_active.return_value = False
        mark.set_active.side_effect = lambda v: setattr(mark.get_active, "return_value", v)
        dialog.get_focus.return_value.is_ancestor.return_value = False
        self.assertFalse(batch.key(97, 4, window=dialog))
        self.assertFalse(batch.selecting)
        w.win.get_focus.return_value = None
        dialog.get_focus.return_value.is_ancestor.side_effect = lambda parent: parent is line
        self.assertTrue(batch.key(97, 4, window=dialog))
        self.assertEqual(batch.paths(), ["visible"])
        self.assertTrue(batch.key(65307, 0, window=dialog))
        self.assertFalse(batch.selecting)
        self.assertEqual(batch.paths(), [])
        self.assertFalse(batch.key(65307, 0, window=dialog))

    def test_picker_escape_from_folder_cancels_only_selection(self):
        w, ui = self.w, self.ui
        ui.gdk.KEY_Escape = 65307
        ui.button.side_effect = lambda *a, **kw: Mock()
        w.edit = dict(project="a", task=None, operationID="draft")
        w.goals.creating = w.busy = w.composing = False
        dialog, folder, toggle = Mock(), Mock(), Mock()
        batch = attachment_selection.Selection(w, ui, ("a",), Mock(), lambda: True, Mock(), toggle)
        folder.is_ancestor.return_value = False
        for focus in (folder, None):
            with self.subTest(folder=focus is folder):
                dialog.get_focus.return_value = focus
                batch.set_mode(True)
                batch.token = object()
                batch.select.grab_focus.reset_mock()
                self.assertFalse(batch.key(65307, 1, window=dialog))
                self.assertTrue(batch.selecting)
                self.assertTrue(batch.key(65307, 0, window=dialog))
                self.assertIsNone(batch.token)
                self.assertFalse(batch.selecting)
                toggle.assert_called_with(False)
                self.assertEqual(batch.select.grab_focus.call_count, int(focus is None))
                self.assertFalse(batch.key(65307, 0, window=dialog))
        batch.select.grab_focus.reset_mock()
        batch.set_mode(True)
        batch.cancel_selection()
        batch.cancel_selection()
        self.assertFalse(batch.selecting)
        batch.select.grab_focus.assert_called_once_with()
        batch.set_mode(True)
        w.generation = 2
        batch.cancel_selection()
        batch.select.grab_focus.assert_called_once_with()
        w.async_call.assert_not_called()
        batch.done.assert_not_called()

    def test_preview_goes_to_containing_directory(self):
        self.p.file = "one/two/file.md"
        self.assertTrue(self.key(key=2))
        self.p.open.assert_called_once_with("a", "one/two", None)

    def test_project_chooser_independent_of_composer(self):
        self.p.project = "b"
        self.assertTrue(self.p.navigate(0, ""))
        self.p.open.assert_called_once_with("b", "", None)
        self.assertEqual(self.w.project, "a")

    def test_focus_and_modifiers(self):
        for mods in (0, 1, 4, 9, 12):
            self.assertFalse(self.key(mods))
        self.assertFalse(self.key(key=3))
        self.w.win.get_focus.return_value.is_ancestor.return_value = False
        self.assertFalse(self.key())
        self.p.open.assert_not_called()

    def test_modal_and_composition(self):
        self.w.inspector.allowed.return_value = False
        self.assertFalse(self.key())
        self.assertFalse(self.p.navigate(0, ""))
        self.w.inspector.allowed.return_value = True
        self.p.preedit = True
        self.assertFalse(self.key())
        self.assertFalse(self.p.navigate(0, ""))
        self.p.open.assert_not_called()

    def test_inspector_owner(self):
        self.p.fixed = True
        self.w.page, self.w.inspector_open = "task", True
        self.assertTrue(self.key())
        self.w.task = "another"
        self.assertFalse(self.key())
        self.w.task, self.w.project = None, "b"
        self.assertFalse(self.key())
        self.w.project, self.w.inspector_open = "a", False
        self.assertFalse(self.key())
        self.p.open.assert_called_once_with("a", "one", None)

    def preview_after_revoke(self, filename, *, fixed=False):
        w, ui = self.w, self.ui
        for row in w.state["projects"]:
            row["folder"] = "/" + row["id"]
        w.task, w.generation = "task-a", 7
        w.busy, w.inspector_open = False, fixed
        w.project_name = lambda row: row["name"]
        ui.tr = lambda en, zh: en
        ui.button.side_effect = lambda *args, **kwargs: Mock()
        w.page = "task" if fixed else "files"
        p = Files(w, ui, fixed=fixed)
        p.projects = p.permitted()
        p.owner = w.project, w.task
        p.picture = Mock()
        p.insert_actions = Mock()
        p.open("a" if fixed else "b", file=filename)
        if filename.endswith(".png"):
            current = p.picture.call_args.args[-1]
        else:
            w.async_call.call_args.args[1](dict(content="text", view=dict(notice="", truncated=True), stamp=()))
            current = next(c.args[1] for c in ui.button.call_args_list if c.args[0] == "Duplicate")
            w.async_call.reset_mock()
        if not fixed:
            w.state["projects"].pop(0)
            p.invalidate()
        w.generation += 1
        return p, current

    def office_preview(self, name="draft.docx", *, fixed=False, saved=None):
        w, ui = self.w, self.ui
        w.state["projects"][0]["folder"] = "/alpha"
        w.task, w.snapshot, w.generation, w.edit = "task-a", {"run": "first"}, 7, None
        w.page, w.inspector_open = ("task", True) if fixed else ("files", False)
        w.busy, w.composing, w.copy_guard = False, False, None
        w.modal.return_value = Mock(), Mock()
        w.project_name = lambda row: row["name"]
        ui.tr = lambda en, zh: en
        ui.button.side_effect = lambda *a, **kw: Mock()
        ui.gio.Cancellable.return_value.is_cancelled.return_value = False
        p = Files(w, ui, fixed=fixed)
        p.projects, p.owner = p.permitted(), (w.project, w.task)
        p.insert_actions = Mock()
        p.open("a", "docs", "docs/" + name, saved_copy=saved)

        self.reload_office = next(c.args[1] for c in reversed(ui.button.call_args_list) if c.args[0] == "Reload")

        def show(stamp):
            ui.button.reset_mock()
            view = dict(kind=Path(name).suffix[1:].lower(), notice="", truncated=True)
            deliver = w.async_call.call_args.args[1]
            w.async_call.reset_mock()
            deliver(dict(content="synthetic preview", view=view, stamp=stamp))
            w.async_call.assert_not_called()
            return [c.args[1] for c in ui.button.call_args_list if c.args[0] == "Open With…"]

        return p, show

    def test_office_preview_explicit_handoff_after_reload(self):
        from unittest.mock import patch
        import workspace_reveal as actions

        for fixed, name in ((False, "draft.docx"), (True, "draft.XLSX"), (True, "draft.pptx")):
            with self.subTest(name=name):
                w, ui = self.w, self.ui
                _, show = self.office_preview(name, fixed=fixed)
                stamp = ((4, 8), [4, 12, 13, 14], "old")
                old, = show(stamp)
                # No automatic launch. Invoke the actual Reload callback captured before show.
                w.copy_guard = Mock()
                self.assertFalse(self.reload_office())
                w.async_call.assert_not_called()
                w.copy_guard = None
                self.assertTrue(self.reload_office())
                new = ((4, 8), [4, 19, 20, 21], "new")
                choose, = show(new)
                w.modal.reset_mock()
                old()
                w.modal.assert_not_called()
                w.copy_guard = Mock()
                choose()
                w.modal.assert_not_called()
                w.copy_guard = None
                choose()
                w.modal.assert_called_once()
                work, loaded = w.async_call.call_args.args
                with patch.object(actions, "_inspect", return_value=(new, None)) as inspect, \
                        patch.object(actions, "applications", return_value=[]) as apps:
                    self.assertEqual(work(), (new, False, []))
                    self.assertEqual(inspect.call_args.args[4], ("a", "docs", new[0], {"docs/" + name: new[1]}))
                    inspect.return_value = ((*new[:2], "different"), None)
                    with self.assertRaises(actions.Reject):
                        work()
                    apps.assert_called_once()
                    w.snapshot["run"] = "second"
                    self.assertFalse(inspect.call_args.args[-1]())
                    loaded((new, False, [(Mock(), False)]))
                    self.assertEqual(w.async_call.call_count, 1)
                    w.modal.return_value[0].close.assert_called_once()

    def test_open_with_distinguishes_list_preview_and_saved_copy(self):
        from unittest.mock import patch
        import workspace_reveal as actions

        w, ui = self.w, self.ui
        project = w.state["projects"][0]
        project["folder"] = "/alpha"
        w.busy, w.modal.return_value = False, (Mock(), Mock())
        w.project_name = lambda row: row["name"]
        ui.gio.Cancellable.return_value.is_cancelled.return_value = False
        ui.glib.idle_add.side_effect = lambda fn, *args: fn(*args)
        stamp = ((4, 8), [4, 12, 13, 14], "version")
        for zh in (False, True):
            ui.tr = lambda en, cn: cn if zh else en
            for view, name, readonly in (
                ("list", "A.pdf", True), ("list", "A copy.pdf", False), ("list", "B.dwg", False),
                ("preview", "C.docx", True), ("preview", "C.docx", False), ("saved", "D.docx", False),
            ):
                with self.subTest(zh=zh, view=view, name=name, readonly=readonly):
                    ui.button.reset_mock()
                    path = "docs/" + name
                    saved = actions.OfficeCopy("a", path, stamp) if view == "saved" else None
                    listing = ("a", "docs", stamp[0], {path: stamp[1]}) if view == "list" else None
                    app, status, note = Mock(), Mock(), Mock()
                    app.get_display_name.return_value = "Viewer"
                    ui.label.return_value = note
                    actions.open_with(w, ui, project, saved, status, lambda: True, path=path,
                                      listing=listing, preview_stamp=stamp if view == "preview" else None)
                    ui.button.call_args.args[1]()
                    w.async_call.call_args.args[1]((stamp, readonly, [(app, False)]))
                    buttons = {call.args[0]: call.args[1] for call in ui.button.call_args_list}
                    status.set_text.assert_not_called()
                    if readonly:
                        self.assertNotIn("Viewer", buttons)
                        buttons[ui.tr("Save a Copy", "制作副本")]()
                        w.async_call.call_args.args[1]("docs/separate " + name)
                        app.launch_uris_async.assert_not_called()
                        msg = status.set_text.call_args.args[0]
                        self.assertIn("separate " + name, msg)
                        self.assertIn(ui.tr("Open With", "打开方式"), msg)
                        self.assertIn(ui.tr("still shows", "仍预览") if view == "preview"
                                      else ui.tr("Reload the folder", "重新加载文件夹"), msg)
                        continue

                    self.assertIn(ui.tr("saved copy", "另存的副本") if saved else ui.tr("directly", "直接修改"),
                                  note.set_text.call_args.args[0])
                    buttons["Viewer"]()
                    handoff = w.async_call.call_args.args[0]
                    with patch.object(actions, "applications", return_value=[(app, False)]), \
                            patch.object(actions, "_dispatch") as dispatch:
                        self.assertTrue(handoff())
                        self.assertEqual(dispatch.call_args.args[3:5], (path, stamp))
                        self.assertIs(dispatch.call_args.kwargs["saved"], saved)
                        dispatch.call_args.args[6]("file:///synthetic")
                    app.launch_uris_async.assert_called_once()
                    app.launch_uris_finish.return_value = True
                    app.launch_uris_async.call_args.args[-1](app, object())
                    msg = status.set_text.call_args.args[0]
                    if view == "list":
                        self.assertIn(name, msg)
                        self.assertIn(ui.tr("updates the list", "只更新列表"), msg)
                    else:
                        self.assertIn(ui.tr("copy", "副本") if saved else ui.tr("this file", "当前文件"), msg)

    def copy_locations(self, *, readonly=False):
        import local_reading as local
        import reading_panel

        w, ui = self.w, self.ui
        pane, show = self.office_preview("draft.docx", fixed=True)
        stamp = ((4, 8), [4, 12, 13, 14], "old")
        choose, = show(stamp)
        original, target = "docs/draft.docx", "docs/notes.docx"
        pane.preview_filter = ((pane.filter_source(), stamp[0]), ("draft.docx", 0, 10), original, 17)
        if readonly:
            app = Mock()
            choose()
            w.async_call.call_args.args[1]((stamp, True, [(app, False)]))
            self.action("Save a Copy")()
            w.async_call.call_args.args[1](target)
            app.launch_uris_async.assert_not_called()
            self.assertEqual(pane.file, original)
        else:
            saved = local.OfficeCopy("a", target, (stamp[0], [4, 15, 16, 17], "saved"))
            reading_panel.open_copy(pane, "a", saved)
            self.reload_office = self.action("Reload")
            show(saved.stamp)
            self.assertEqual(pane.file, target)
        self.assertEqual(pane.preview_filter[1][0], "draft.docx")
        w.modal.reset_mock()
        w.async_call.reset_mock()
        return pane, show, self.action("Locate original and copy")

    def action(self, title):
        return next(c.args[1] for c in reversed(self.ui.button.call_args_list) if c.args[0] == title)

    def locations_listing(self, directory=(4, 8)):
        # A similarly named file sorts earlier. The current files may both have new inodes.
        names = ["A draft.docx", "notes.docx", "draft.docx"]
        return dict(entries=[dict(name=name, folder=False) for name in names], limited=False,
                    selection=("a", "docs", directory, {
                        "docs/" + name: [4, n, 21, 22] for n, name in enumerate(names, 30)}))

    def test_locate_after_external_save(self):
        w, ui = self.w, self.ui
        for readonly in (False, True):
            with self.subTest(readonly=readonly):
                pane, show, old = self.copy_locations(readonly=readonly)
                ui.scroll.return_value.get_vadjustment.return_value.get_value.return_value = 0
                self.assertTrue(self.reload_office())
                show(((4, 8), [4, 23, 24, 25], "external"))
                old()
                w.async_call.assert_not_called()
                self.action("Locate original and copy")()
                w.async_call.assert_called_once()
                self.assertIsNone(pane.preview_filter)
                pane.filter.get_text.return_value = ""
                ui.button.reset_mock()
                w.async_call.call_args.args[1](self.locations_listing())
                rows = [c.args[0] for c in ui.button.call_args_list if c.args[0].endswith(".docx")]
                self.assertEqual(rows, ["Original location · draft.docx", "Copy location · notes.docx",
                                        "A draft.docx"])
                w.modal.assert_not_called()
                w.async_call.assert_called_once()
                self.action(rows[int(readonly)])()
                self.assertEqual(pane.file, "docs/notes.docx" if readonly else "docs/draft.docx")
                w.modal.assert_not_called()
                ui.label.reset_mock()
                self.assertEqual(show(((4, 99), [4, 23, 24, 25], "external")), [])
                self.assertIn("Cannot verify the original folder", ui.label.return_value.set_text.call_args.args[0])
                self.assertFalse(any(c.args[0] == "synthetic preview" for c in ui.label.call_args_list))

    def test_locate_rejects_stale_scope_and_protects_editor(self):
        w, ui = self.w, self.ui
        for change in ("editor", "run", "revoke", "directory", "late", "hidden"):
            with self.subTest(change=change):
                pane, _, locate = self.copy_locations()
                w.edit = dict(content="draft", files=["kept"])
                if change == "editor":
                    w.copy_guard = Mock()
                elif change == "run":
                    w.snapshot["run"] = "next"
                elif change == "revoke":
                    w.state["projects"][0]["files"] = False
                ui.button.reset_mock()
                locate()
                if change in ("editor", "run", "revoke"):
                    w.async_call.assert_not_called()
                    self.assertEqual(pane.file, "docs/notes.docx")
                    w.state["projects"][0]["files"] = True
                else:
                    deliver = w.async_call.call_args.args[1]
                    reply = self.locations_listing((4, 99) if change == "directory" else (4, 8))
                    if change == "late":
                        w.task = "other"
                    if change == "hidden":
                        del reply["selection"][3]["docs/notes.docx"]
                    pane.filter.get_text.return_value = ""
                    deliver(reply)
                    titles = [c.args[0] for c in ui.button.call_args_list]
                    self.assertFalse(any(title.startswith("Copy location") for title in titles))
                    self.assertNotIn("notes.docx", titles)
                    if change != "hidden":
                        self.assertNotIn("Open With…", titles)
                    else:
                        self.assertIn("Original location · draft.docx", titles)
                        self.assertIn("Could not locate both", ui.label.return_value.set_text.call_args.args[0])
                self.assertEqual(w.edit, dict(content="draft", files=["kept"]))
                w.modal.assert_not_called()

    def test_locate_reopened_inspector_only_in_original_run(self):
        w, ui = self.w, self.ui
        for change in ("same", "run", "task", "return", "root", "revoked"):
            with self.subTest(change=change):
                pane, _, stale = self.copy_locations()
                w.inspector_open = False
                pane.reset()
                if change == "run":
                    w.snapshot["run"] = "other"
                elif change == "task":
                    w.task = "other"
                elif change == "return":
                    w.generation += 2
                elif change == "root":
                    w.state["projects"][0]["folder"] = "/other"
                elif change == "revoked":
                    w.state["projects"][0]["files"] = False
                    pane.invalidate()
                    w.state["projects"][0]["files"] = True
                w.inspector_open = True
                ui.tr = lambda en, zh: zh
                ui.button.reset_mock()
                pane.activate("a")
                pane.filter.get_text.return_value = ""
                w.async_call.call_args.args[1](dict(entries=[], limited=False))
                w.async_call.reset_mock()
                stale()
                w.async_call.assert_not_called()
                actions = [c.args[1] for c in ui.button.call_args_list if c.args[0] == "定位原件和副本"]
                if change != "same":
                    self.assertEqual(actions, [])
                    self.assertIsNone(pane.last_copy_locations)
                    continue
                locate, = actions
                locate()
                self.assertEqual(pane.folder, "docs")
                pane.filter.get_text.return_value = ""
                w.async_call.call_args.args[1](self.locations_listing())
                self.assertTrue(callable(self.action("原件位置 · draft.docx")))
                self.assertTrue(callable(self.action("副本位置 · notes.docx")))
                w.modal.assert_not_called()

    def test_locate_from_filtered_readonly_list(self):
        w, ui = self.w, self.ui
        pane, _ = self.office_preview(fixed=True)
        pane.open("a", "docs")
        old_filter = pane.filter
        ui.gtk.SearchEntry.side_effect = lambda **kw: Mock()
        old_filter.get_text.return_value = "A.pdf"
        stamp = ((4, 8), [4, 12, 13, 14], "pdf")
        files = {"docs/A.pdf": stamp[1]}
        deliver = w.async_call.call_args.args[1]
        deliver(dict(entries=[dict(name="A.pdf", folder=False)], limited=False,
                     selection=("a", "docs", stamp[0], files)))
        self.action("Open With…")()
        app = Mock()
        w.async_call.call_args.args[1]((stamp, True, [(app, False)]))
        self.action("Save a Copy")()
        w.async_call.call_args.args[1]("docs/A copy.pdf")
        app.launch_uris_async.assert_not_called()
        old_filter.set_text.assert_not_called()
        self.action("Locate original and copy")()
        self.assertIsNot(pane.filter, old_filter)
        pane.filter.get_text.return_value = ""
        ui.button.reset_mock()
        w.async_call.call_args.args[1](dict(
            entries=[dict(name="A copy.pdf", folder=False), dict(name="A.pdf", folder=False)],
            limited=False, selection=("a", "docs", stamp[0], {**files, "docs/A copy.pdf": [4, 19, 20, 21]})))
        self.assertTrue(callable(self.action("Copy location · A copy.pdf")))
        self.assertEqual(sum(c.args[0] == "Open With…" for c in ui.button.call_args_list), 2)
        pane.filter.set_text.assert_not_called()
        app.launch_uris_async.assert_not_called()

    def test_preview_never_promotes_a_stale_copy_or_plain_text(self):
        import workspace_reveal as actions

        stamp = ((4, 8), [4, 12, 13, 14], "old")
        saved = actions.OfficeCopy("a", "docs/draft.docx", stamp)
        _, show = self.office_preview(saved=saved)
        self.assertEqual(show((stamp[0], [4, 22, 13, 14], "old")), [])
        _, show = self.office_preview(saved=saved)
        self.assertEqual(len(show(stamp)), 1)
        _, show = self.office_preview("note.txt")
        self.assertEqual(show(stamp), [])

    def test_replaced_copy_requires_manual_reload_before_showing_content(self):
        import local_reading as local

        stamp = ((4, 8), [4, 12, 13, 14], "saved")
        for name, kind in (("draft.docx", local.OfficeCopy), ("note.txt", local.SavedCopy)):
            with self.subTest(name=name):
                saved = kind("a", "docs/" + name, stamp)
                pane, show = self.office_preview(name, fixed=True, saved=saved)
                self.ui.label.reset_mock()
                # Even identical bytes cannot identify a different inode as this receipt.
                changed = (stamp[0], [4, 22, 13, 14], stamp[2])
                self.assertEqual(show(changed), [])
                self.assertIn("Reload", self.ui.label.return_value.set_text.call_args.args[0])
                self.ui.button.assert_not_called()
                pane.insert_actions.assert_not_called()
                self.assertFalse(any(c.args[0] == "synthetic preview" for c in self.ui.label.call_args_list))
                self.assertTrue(self.reload_office())
                self.assertEqual(len(show(changed)), int(kind is local.OfficeCopy))
                pane.insert_actions.assert_called_once()
                self.assertTrue(any(c.args[0] == "synthetic preview" for c in self.ui.label.call_args_list))
        pane, show = self.office_preview("note.txt", saved=local.SavedCopy("a", "docs/note.txt", stamp))
        self.assertEqual(show(stamp), [])
        pane.insert_actions.assert_called_once()

    def test_independent_preview_still_allows_duplicate(self):
        p, duplicate = self.preview_after_revoke("memo.txt")
        duplicate()
        self.w.async_call.assert_called_once()
        finish = self.w.async_call.call_args.args[1]
        p.reset()
        finish("memo copy.txt")
        self.assertEqual(p.file, "memo.txt")

    def test_independent_picture_still_checks_its_own_grant(self):
        p, current = self.preview_after_revoke("pic.png")
        self.assertTrue(current())
        self.w.state["projects"][0]["files"] = False
        self.assertFalse(current())

    def test_task_inspector_still_fences_a_new_generation(self):
        _, duplicate = self.preview_after_revoke("memo.txt", fixed=True)
        duplicate()
        self.w.async_call.assert_not_called()
        _, current = self.preview_after_revoke("pic.png", fixed=True)
        self.assertFalse(current())

    def test_stale_hidden_revoked(self):
        self.p.generation += 1
        self.assertFalse(self.p.navigate(0, ""))
        self.p.page.get_mapped.return_value = False
        self.assertFalse(self.key())
        self.p.page.get_mapped.return_value = True
        self.w.page = "tools"
        self.assertFalse(self.key())
        self.w.page = "files"
        self.w.state["projects"][0]["files"] = False
        self.assertFalse(self.key())
        self.p.open.assert_not_called()


    def filtered_preview(self, fixed=False, *, refresh=False, tools=False, create=False, filtered=True,
                         reload_y=0, anchor_entry=None):
        w, ui = self.w, self.ui
        w.state["projects"][0] = dict(id="a", files=True, name="Lab", folder="/alpha")
        w.state["projects"][1] = dict(id="b", files=True, name="Lab", folder="/beta")
        w.task, w.page, w.generation, w.edit = "task-a", "task", 7, None
        w.snapshot = dict(run="one")
        w.inspector_open = fixed
        w.project_name = lambda row: row["name"]
        ui.history_panel = history_panel
        ui.tr = lambda en, zh: en
        ui.button.side_effect = lambda *a, **kw: Mock()
        ui.gtk.SearchEntry.side_effect = lambda **kw: Mock()
        p = Files(w, ui, fixed=fixed)
        p.activate("a")  # Space activates before the main page switches.
        if not fixed:
            w.page = "files"
        p.filter.get_text.return_value = ""
        self.reply = dict(entries=[dict(name="file.txt", folder=False)], limited=False,
                          newFolder=("a", "", (4, 9, 20)))
        if anchor_entry is not None:
            self.reply["selection"] = ("a", "", (4, 9), {"file.txt": [4, 12, 32, 35]})
            ui.button.side_effect = lambda *a, **kw: anchor_entry if a[0] == "file.txt" else Mock()
        w.async_call.call_args.args[1](self.reply)
        p.filter.get_visible.return_value = filtered
        if filtered:
            p.find()
            field = p.filter.get_delegate()
            field.get_text.return_value = "file"
            field.get_property.return_value = 3
            field.get_position.return_value = 1
        if refresh:
            w.copy_guard = None
            ui.scroll.return_value.get_vadjustment.return_value.get_value.return_value = reload_y
            self.assertTrue(self.reload_folder())
        else:
            ui.scroll.return_value.get_vadjustment.return_value.get_value.return_value = 274.5
            label = "New Folder" if create else "file.txt"
            click = next(c.args[1] for c in reversed(ui.button.call_args_list) if c.args[0] == label)
            if create:
                w.modal.return_value = Mock(), Mock()
                ui.gtk.Entry.return_value.get_text.return_value = "child"
                click()
                submit = next(c.args[1] for c in reversed(ui.button.call_args_list) if c.args[0] == "Create")
                submit()
                w.async_call.call_args.args[1]("child")
                self.assertEqual(p.folder, "child")
                _, child, loaded = self.pending_filter(p)
                loaded(dict(entries=[], limited=False, newFolder=("a", "child", (4, 10, 21))))
                child.set_text.assert_not_called()
            else:
                self.assertTrue(click())
            if tools:
                p.leave()
                w.page = "tools"
                w.page = "files"
                p.resume()
                self.assertEqual(p.file, "file.txt")
            ui.scroll.return_value = Mock()
            adj = ui.scroll.return_value.get_vadjustment()
            adj.get_upper.return_value, adj.get_page_size.return_value = 1000, 600
            self.assertTrue(p.up(p.generation))
        return self.pending_filter(p)

    def reload_folder(self):
        action = next(call.args[1] for call in reversed(self.ui.button.call_args_list) if call.args[0] == "Reload")
        return action()

    def pending_filter(self, p):
        w = self.w
        w.win.get_focus.return_value = p.reload
        search = p.filter
        search.get_visible.return_value = False
        search.get_text.return_value = ""

        def set_text(value):
            search.get_text.return_value = value

        def set_visible(value):
            search.get_visible.return_value = value

        search.set_text.side_effect = set_text
        search.set_visible.side_effect = set_visible
        return p, search, w.async_call.call_args.args[1]

    def test_filter_returns_after_fresh_listing(self):
        for fixed in (False, True):
            with self.subTest(fixed=fixed):
                p, search, show = self.filtered_preview(fixed)
                search.set_text.assert_not_called()
                show(self.reply)
                self.assertEqual(search.get_text(), "file")
                search.grab_focus.assert_called_once()
                search.get_delegate().select_region.assert_called_once_with(3, 1)
                self.assertIsNone(p.batch)
                self.assertIsNone(p.preview_filter)
                self.w.input.grab_focus.assert_not_called()

    def test_new_folder_returns_to_original_filtered_parent_only(self):
        for change in ("same", "identity", "run", "root", "revoked", "other focus", "new filter"):
            with self.subTest(change=change):
                p, search, show = self.filtered_preview(fixed=True, create=True)
                w = self.w
                if change == "identity":
                    self.reply["newFolder"] = ("a", "", (4, 11, 21))
                elif change == "run":
                    w.snapshot["run"] = "next"
                elif change == "root":
                    w.state["projects"][0]["folder"] = "/replacement"
                elif change == "revoked":
                    w.state["projects"][0]["files"] = False
                elif change == "other focus":
                    w.win.get_focus.return_value = w.input
                elif change == "new filter":
                    p.find()
                    search.set_text("new")
                    search.grab_focus.reset_mock()
                show(self.reply)
                if change == "same":
                    self.assertEqual(search.get_text(), "file")
                    search.get_delegate().select_region.assert_called_once_with(3, 1)
                    self.ui.scroll.return_value.add_tick_callback.assert_called_once()
                else:
                    expected = {"other focus": "file", "new filter": "new"}.get(change, "")
                    self.assertEqual(search.get_text(), expected)
                    search.grab_focus.assert_not_called()
                    self.ui.scroll.return_value.add_tick_callback.assert_not_called()

    def test_rename_follows_filtered_row_not_original_name(self):
        source = "one/two/file.txt"
        directory = (self.p.filter_source(), (4, 9))
        mark = (" FiLE ", 4, 1)
        self.p.preview_filter = directory, mark, source, 274.5
        for leaf, position in (("file (2).txt", 274.5), ("other.txt", 0)):
            target = "one/two/" + leaf
            transfer_panel.open_moved(self.p, "a", source, target)
            self.p.open.assert_called_with("a", "one/two", target, preview_filter=(directory, mark, target, position))

    def test_rename_or_move_of_copy_keeps_original_anchor(self):
        saved = self.p.preview_filter = ((self.p.filter_source(), (4, 9)), ("file", 3, 1), "one/two/file.txt", 55)
        source = "one/two/file copy.txt"
        transfer_panel.open_moved(self.p, "a", source, "one/two/new.txt")
        self.p.open.assert_called_with("a", "one/two", "one/two/new.txt", preview_filter=saved)
        transfer_panel.open_moved(self.p, "a", source, "one/file.txt")
        self.p.open.assert_called_with("a", "one", "one/file.txt", preview_filter=saved)

    def test_after_move_back_returns_to_source_but_alt_up_opens_destination(self):
        p = self.p
        self.w.generation = 1
        key = p.filter_source(), (4, 9)
        mark = ("file", 3, 1)
        p.preview_filter = key, mark, "one/two/file.txt", 55
        transfer_panel.open_moved(p, "a", "one/two/file.txt", "file.txt")
        saved = key, mark, None, 55
        p.open.assert_called_once_with("a", "", "file.txt", preview_filter=saved)
        p.file, p.folder, p.preview_filter = "file.txt", "", saved
        self.assertTrue(p.up(p.generation, back=True))
        p.open.assert_called_with("a", "one/two", None, preview_filter=saved)
        self.assertTrue(self.key())
        p.open.assert_called_with("a", "", None)
        p.open.reset_mock()
        self.w.generation += 1
        self.assertFalse(p.up(p.generation, back=True))
        p.open.assert_not_called()

    def test_file_position_after_preview_and_toolbox(self):
        for fixed, tools in ((False, False), (True, False), (False, True)):
            with self.subTest(fixed=fixed, tools=tools):
                _, search, show = self.filtered_preview(fixed, tools=tools)
                show(self.reply)
                self.assertEqual(search.get_text(), "file")
                search.get_delegate().select_region.assert_called_once_with(3, 1)
                view = self.ui.scroll.return_value
                adj = view.get_vadjustment()
                view.add_tick_callback.assert_called_once()
                tick = view.add_tick_callback.call_args.args[0]
                self.assertTrue(tick(view, None))
                adj.set_value.assert_not_called()
                self.assertFalse(tick(view, None))
                adj.set_value.assert_called_once_with(274.5)

    def test_unfiltered_move_back_keeps_destination_directory(self):
        p = self.p
        p.directory_key = p.filter_source(), (4, 9)
        p.filter = None
        self.assertIsNone(p.listing_bookmark(None, 55))
        self.assertIsNone(p.listing_bookmark("one/two/file.txt", 0))
        p.preview_filter = p.listing_bookmark("one/two/file.txt", 55)
        transfer_panel.open_moved(p, "a", "one/two/file.txt", "file.txt")
        p.file, p.folder = "file.txt", ""
        p.preview_filter = p.open.call_args.kwargs["preview_filter"]
        self.assertTrue(p.up(p.generation, back=True))
        p.open.assert_called_with("a", "", None)

    def test_unfiltered_preview_returns_to_scroll_position_without_opening_search(self):
        for fixed, tools in ((False, False), (True, False), (False, True)):
            with self.subTest(fixed=fixed, tools=tools):
                _, search, show = self.filtered_preview(fixed, tools=tools, filtered=False)
                show(self.reply)
                self.assertFalse(search.get_visible())
                search.grab_focus.assert_not_called()
                search.set_text.assert_not_called()
                view = self.ui.scroll.return_value
                view.add_tick_callback.assert_called_once()
                tick = view.add_tick_callback.call_args.args[0]
                self.assertTrue(tick(view, None))
                self.assertFalse(tick(view, None))
                view.get_vadjustment().set_value.assert_called_once_with(274.5)

    def test_unfiltered_return_yields_to_navigation_and_user_input(self):
        for case in ("focus", "changed directory", "deleted", "find", "wheel", "task"):
            with self.subTest(case=case):
                p, search, show = self.filtered_preview(True, filtered=False)
                if case == "focus":
                    self.w.win.get_focus.return_value = self.w.input
                elif case == "changed directory":
                    self.reply["newFolder"] = ("a", "", (4, 10, 20))
                elif case == "deleted":
                    self.reply["entries"] = []
                show(self.reply)
                view = self.ui.scroll.return_value
                if case in ("focus", "changed directory", "deleted"):
                    view.add_tick_callback.assert_not_called()
                    continue
                tick = view.add_tick_callback.call_args.args[0]
                self.assertTrue(tick(view, None))
                if case == "wheel":
                    self.ui.gtk.EventControllerScroll.new.return_value.connect.call_args.args[1]()
                    view.remove_tick_callback.assert_called_once()
                else:
                    if case == "find":
                        p.find()
                        self.assertTrue(search.get_visible())
                    else:
                        self.w.task = "other"
                    self.assertFalse(tick(view, None))
                view.get_vadjustment().set_value.assert_not_called()

    def test_position_requires_original_file_and_current_view(self):
        for case in ("deleted", "renamed", "subfolder", "moved focus", "root", "run", "tools", "typing", "cancel"):
            with self.subTest(case=case):
                _, search, show = self.filtered_preview(tools=True)
                if case == "deleted":
                    self.reply["entries"] = []
                elif case == "renamed":
                    self.reply["entries"][0]["name"] = "FILE.txt"
                elif case == "subfolder":
                    self.reply["entries"][0]["folder"] = True
                elif case == "moved focus":
                    self.w.win.get_focus.return_value = self.w.input
                show(self.reply)
                view = self.ui.scroll.return_value
                if case in ("deleted", "renamed", "subfolder", "moved focus"):
                    view.add_tick_callback.assert_not_called()
                    continue
                view.add_tick_callback.assert_called_once()
                if case == "root":
                    self.w.state["projects"][0]["folder"] = "new-root"
                elif case == "run":
                    self.w.snapshot["run"] = "other"
                elif case == "tools":
                    self.w.page = "tools"
                elif case == "typing":
                    search.set_text("another")
                else:
                    search.connect.call_args.args[1](search)
                    view.remove_tick_callback.assert_called_once()
                    continue
                self.assertFalse(view.add_tick_callback.call_args.args[0](view, None))
                view.get_vadjustment().set_value.assert_not_called()

    def test_reload_list_position_after_external_edit(self):
        for fixed in (False, True):
            for filtered in (False, True):
                with self.subTest(fixed=fixed, filtered=filtered):
                    _, search, show = self.filtered_preview(fixed, refresh=True, filtered=filtered, reload_y=274.5)
                    view = self.ui.scroll.return_value
                    adj = view.get_vadjustment()
                    adj.get_upper.return_value, adj.get_page_size.return_value = 1200, 500
                    view.add_tick_callback.reset_mock()
                    adj.set_value.reset_mock()
                    reply = dict(self.reply, entries=[dict(name="file.docx", folder=False)],
                                 newFolder=("a", "", (4, 9, 21)))
                    show(reply)
                    if filtered:
                        search.get_delegate().select_region.assert_called_once_with(3, 1)
                    else:
                        search.set_text.assert_not_called()
                        self.assertFalse(search.get_visible())
                    tick = view.add_tick_callback.call_args.args[0]
                    self.assertTrue(tick(view, None))
                    self.assertFalse(tick(view, None))
                    adj.set_value.assert_called_once_with(274.5)

    def test_reload_position_after_sibling_insert(self):
        for fixed in (False, True):
            for change in ("insert", "replace", "remove", "renamed", "missing-index"):
                with self.subTest(fixed=fixed, change=change):
                    old, fresh = Mock(), Mock()
                    old.translate_coordinates.return_value = (0, 260)
                    old.get_height.return_value = 38
                    old.get_mapped.return_value = True
                    view = self.ui.scroll.return_value
                    adj = view.get_vadjustment()
                    adj.get_upper.return_value, adj.get_page_size.return_value = 1200, 500
                    _, search, show = self.filtered_preview(
                        fixed, refresh=True, filtered=fixed, reload_y=274.5, anchor_entry=old)
                    self.ui.button.side_effect = lambda *a, **kw: fresh if a[0] == "file.txt" else Mock()
                    fresh.get_mapped.return_value = True
                    fresh.translate_coordinates.return_value = (0, 307)
                    entries = [dict(name="a-file.txt", folder=False)]
                    stamps = {"a-file.txt": [4, 99, 2, 2]}
                    if change != "remove":
                        name = "File.txt" if change == "renamed" else "file.txt"
                        entries.append(dict(name=name, folder=False))
                        stamps[name] = [4, 15 if change == "replace" else 12, 55, 55]
                    reply = dict(self.reply, entries=entries, selection=("a", "", (4, 9), stamps))
                    if change == "missing-index":
                        del reply["selection"]
                    view.add_tick_callback.reset_mock()
                    adj.set_value.reset_mock()
                    show(reply)
                    tick = view.add_tick_callback.call_args.args[0]
                    self.assertTrue(tick(view, None))
                    self.assertFalse(tick(view, None))
                    adj.set_value.assert_called_once_with(321.5 if change == "insert" else 274.5)
                    if fixed:
                        search.get_delegate().select_region.assert_called_once_with(3, 1)
                    fresh.grab_focus.assert_not_called()
                    old.grab_focus.assert_not_called()

    def test_reload_respects_active_editor_and_current_run(self):
        p, _, show = self.filtered_preview(True, refresh=True, filtered=False, reload_y=80)
        show(self.reply)
        generation = p.generation
        self.w.async_call.reset_mock()
        self.w.copy_guard = Mock()
        self.assertFalse(self.reload_folder())
        self.w.copy_guard.assert_not_called()
        self.w.copy_guard = None
        self.w.snapshot["run"] = "next"
        self.assertFalse(self.reload_folder())
        self.assertEqual(p.generation, generation)
        self.w.async_call.assert_not_called()

    def test_reload_filters_new_listing_not_old_rows(self):
        for fixed in (False, True):
            with self.subTest(fixed=fixed):
                p, search, show = self.filtered_preview(fixed, refresh=True)
                self.assertTrue(self.reload_folder())
                p, current, latest = self.pending_filter(p)
                show(self.reply)
                search.set_text.assert_not_called()
                current.set_text.assert_not_called()
                self.reply.update(entries=[], newFolder=("a", "", (4, 9, 21)))
                latest(self.reply)
                self.assertEqual(current.get_text(), "file")
                current.get_delegate().select_region.assert_called_once_with(3, 1)
                self.assertIsNone(p.batch)

    def test_return_does_not_take_focus_back_from_input(self):
        p, search, show = self.filtered_preview(True)
        self.w.win.get_focus.return_value = self.w.input
        show(self.reply)
        self.assertEqual(search.get_text(), "file")
        search.grab_focus.assert_not_called()
        search.get_delegate().select_region.assert_not_called()

    def test_stale_filter_return(self):
        self.check_stale_filter(refresh=False)

    def test_stale_filter_reload(self):
        self.check_stale_filter(refresh=True)

    def check_stale_filter(self, *, refresh):
        for change in ("revoke", "task", "run", "generation", "folder", "directory", "root", "unknown",
                       "project", "leave", "clear", "typing"):
            with self.subTest(change=change):
                p, search, show = self.filtered_preview(refresh=refresh)
                w = self.w
                if change == "revoke":
                    w.state["projects"][0]["files"] = False
                elif change == "task":
                    w.task = "task-b"
                elif change == "run":
                    w.snapshot["run"] = "two"
                elif change == "generation":
                    w.generation += 1
                elif change == "folder":
                    p.navigate(p.generation, "sub")
                elif change == "directory":
                    self.reply["newFolder"] = ("a", "", (4, 10, 20))
                elif change == "root":
                    w.state["projects"][0]["folder"] = "/other"
                elif change == "unknown":
                    del self.reply["newFolder"]
                elif change == "project":
                    p.activate("b")
                elif change == "leave":
                    p.leave()
                else:
                    p.find()
                    if change == "clear":
                        next(c.args[1] for c in search.connect.call_args_list if c.args[0] == "stop-search")(search)
                    else:
                        search.set_text("new")
                    search.grab_focus.reset_mock()
                show(self.reply)
                self.assertEqual(search.get_text(), "new" if change == "typing" else "")
                search.grab_focus.assert_not_called()
                if p.filter is not search:
                    p.filter.set_text.assert_not_called()
                    p.filter.grab_focus.assert_not_called()

    def preview(self):
        self.ui.tr = lambda en, zh: en
        self.w.project_name = lambda row: row["name"]
        self.p.projects = self.p.permitted()
        self.p.file = "one/two/record.docx"
        self.p.root_link = Mock()

    def test_repeated_label_changes_leave_the_listing_in_place(self):
        for fixed in (False, True):
            with self.subTest(fixed=fixed):
                p, search, show = self.filtered_preview(fixed)
                show(self.reply)
                generation, directory = p.generation, p.directory_key
                p.root_link = Mock()
                self.w.project_name = lambda row: row["name"] + (
                    " · Alpha" if row["name"] == self.w.state["projects"][1]["name"] else ""
                )
                for index, new, expected in ((1, "Other", "Lab"), (0, "Other", "Other · Alpha"), (0, "New", "New")):
                    rows = self.w.state["projects"]
                    rows[index] = dict(rows[index], name=new)
                    p.invalidate()
                    self.assertEqual((p.generation, p.directory_key), (generation, directory))
                    self.assertIs(p.filter, search)
                    self.assertEqual(search.get_text(), "file")
                    p.root_link.set_tooltip_text.assert_called_with("Go to Project Root · " + expected)
                    if not fixed:
                        self.w.space_root.assert_called_with(expected)

    def test_label_change_with_new_root_or_grant_closes_listing(self):
        for change in (dict(folder="/other"), dict(id="new"), dict(files=False)):
            with self.subTest(change=change):
                p, search, show = self.filtered_preview(True)
                rows = self.w.state["projects"]
                rows[0] = dict(rows[0], name="New", **change)
                p.invalidate()
                show(self.reply)
                self.assertIsNone(p.project)
                self.assertIsNone(p.filter)
                search.set_text.assert_not_called()

    def rename_menu(self):
        w, ui = self.w, self.ui
        w.busy, w.generation = False, 8
        w.state["projects"][0]["folder"] = "/alpha"
        w.project_name = lambda row: row["name"]
        w.modal.return_value = Mock(), Mock()
        ui.tr = lambda en, zh: en
        ui.gtk.Entry.return_value.get_text.return_value = "Updated"
        Library(w, ui).menu(Mock(), project=w.state["projects"][0])
        next(c.args[1] for c in ui.button.call_args_list if c.args[0] == "Rename")()
        return next(c.args[1] for c in ui.button.call_args_list if c.args[0] == "Save")

    def test_local_rename_does_not_retire_current_file_actions(self):
        self.rename_menu()()
        w = self.w
        self.assertTrue(w.busy)
        work, finish = w.async_call.call_args.args
        work()
        w.call.assert_called_once_with(action="compose", mode="renameProject", projectID="a",
                                       previous="Lab", name="Updated")
        finish(dict(ok=True))
        self.assertFalse(w.busy)
        self.assertEqual(w.generation, 8)
        w.refresh.assert_called_once()

    def test_local_rename_fences_changed_project_while_dialog_open(self):
        save = self.rename_menu()
        self.w.state["projects"][0] = dict(self.w.state["projects"][0], folder="/changed")
        save()
        self.w.async_call.assert_not_called()
        self.assertFalse(self.w.busy)
        self.w.modal.return_value[0].close.assert_not_called()

    def test_label_change_leaves_editor_generation_intact(self):
        self.preview()
        self.w.state["projects"][0] = dict(id="a", files=True, name="Orders")
        self.p.invalidate()
        self.assertEqual(self.p.generation, 0)
        self.assertEqual(self.p.file, "one/two/record.docx")
        self.w.space_root.assert_called_once_with("Orders")
        self.p.root_link.set_tooltip_text.assert_called_once_with("Go to Project Root · Orders")
        self.ui.clear.assert_not_called()

    def test_other_label_change_updates_disambiguation_in_inspector(self):
        self.p.fixed = True
        self.preview()
        self.w.state["projects"][1] = dict(id="b", files=True, name="Other")
        self.p.invalidate()
        self.assertEqual(self.p.generation, 0)
        self.assertEqual(self.p.projects["b"]["name"], "Other")
        self.p.root_link.get_child().get_last_child().set_text.assert_called_once_with("Lab")
        self.w.space_root.assert_not_called()

    def test_rename_does_not_mask_scope_change(self):
        for change in (dict(folder="/other"), dict(id="changed"), dict(files=False)):
            with self.subTest(change=change):
                self.w.state["projects"][0] = dict(id="a", files=True, name="Lab")
                self.p = Files(self.w, self.ui, fixed=True)
                self.p.project = "a"
                self.preview()
                self.w.state["projects"][0] = dict(id="a", files=True, name="New") | change
                self.p.invalidate()
                self.assertGreater(self.p.generation, 0)
                self.assertIsNone(self.p.file)
                self.assertIsNone(self.p.root_link)

    def test_project_picker_still_refreshes(self):
        self.p.projects = self.p.permitted()
        self.p.project = None
        self.p.choose = Mock()
        self.w.state["projects"][0] = dict(id="a", files=True, name="New")
        self.p.invalidate()
        self.p.choose.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
