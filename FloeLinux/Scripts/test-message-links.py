#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Message links are read only on explicit visits, including earlier turns."""

from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-task-browser.py")))
import message_links as links
import task_browser
from store import uid

LINK = "https://reading.example.org/a_(b)"


class Locations(unittest.TestCase):
    def test_boundaries(self):
        raw = f"📖 阅读（{LINK}），[next]({LINK})."
        self.assertEqual([raw[a:b] for a, b, _ in links.links(raw)], [LINK, LINK])
        self.assertEqual(len(links.links((LINK + " ") * 100)), 32)
        self.assertFalse(links.links(LINK + "a" * 5000))

    def test_rejected(self):
        for raw in (
            "http://example.org",
            "https://127.0.0.1",
            "https://user@example.org",
            LINK + "?token=invalid",
            "file:///fake",
            "prefix" + LINK,
        ):
            self.assertFalse(links.links(raw), raw)

    def test_literals(self):
        self.assertEqual(task_browser.matches("中A+中a+", "a+"), [(1, 3), (4, 6)])
        self.assertEqual(task_browser.matches("中ß中", "中"), [(0, 1), (2, 3)])
        self.assertFalse(task_browser.matches("foo", ""))
        self.assertFalse(task_browser.matches("a" * 300, "a" * 257))


class Visits(unittest.TestCase):
    base_case = base["Draft"]
    fixture = base_case.fixture
    native = fixture.native
    prepare = fixture.prepare
    row = fixture.row
    mutate = fixture.mutate
    context = fixture.context

    def setUp(self):
        self.base_case.setUp(self)
        self.w = Mock(
            closed=False,
            page="task",
            temp=None,
            task=self.key,
            project=None,
            root=self.root,
            state={"online": True},
            snapshot=dict(self.info),
            generation=7,
        )
        self.label = Mock()
        self.label.get_root.return_value = self.w.win
        self.label.get_text.return_value = LINK
        self.i = self.w.inspector
        self.i.menu = None
        self.i.bound = self.owner
        self.i.browser.service = self.service
        self.mutate(self.key, output=LINK)

    def request(self, cid=None):
        links.follow(self.w, Mock(), self.label, cid, "answer", LINK, links.links(LINK)[0])
        work, finish = self.w.async_call.call_args.args
        result = work()
        self.i.browser.start.assert_not_called()
        return lambda: finish(result)

    def rendered_link(self):
        ui = Mock()
        ui.tr = lambda en, zh: en
        callbacks = {}
        self.label.get_use_markup.return_value = False
        self.label.connect.side_effect = lambda signal, callback: callbacks.update({signal: callback})
        links.attach(self.w, ui, self.label, None, "answer")

        def tag():
            return self.label.set_markup.call_args.args[0].split('href="')[1].split('"')[0]

        def render():
            callbacks["notify::label"](self.label)
            return tag()

        def activate(value):
            self.assertTrue(callbacks["activate-link"](self.label, value))

        self.w.async_call.side_effect = lambda read, finish: finish(read())
        self.w.win.pick.return_value = self.label
        return ui, render, activate, callbacks

    def move_and_render(self, render):
        self.fixture.move_to_project(self)
        self.w.generation += 1
        self.w.project = self.w.snapshot["projectID"] = self.grant
        self.i.bound = self.owner = (*self.owner[:4], self.w.generation)
        self.label.get_text.return_value = ""
        render()
        self.label.get_text.return_value = LINK
        return render()

    def test_old_activation_does_not_follow_moved_thread(self):
        _, render, activate, _ = self.rendered_link()
        previous = render()
        current = self.move_and_render(render)
        activate(previous)
        self.i.browser.start.assert_not_called()
        activate(current)
        self.i.browser.start.assert_called_once_with(LINK)

    def test_press_does_not_cross_move_even_when_release_uses_new_tag(self):
        ui, render, activate, callbacks = self.rendered_link()
        click = ui.gtk.GestureClick.return_value
        gesture = dict(call.args for call in click.connect.call_args_list)
        gesture["pressed"](click, 1, 10, 20)
        callbacks["unmap"](self.label)
        current = self.move_and_render(render)
        gesture["released"]()
        activate(current)
        self.i.browser.start.assert_not_called()
        ui.glib.idle_add.call_args.args[0]()
        gesture["pressed"](click, 1, 10, 20)
        self.assertEqual(render(), current)
        gesture["released"]()
        activate(current)
        self.i.browser.start.assert_called_once_with(LINK)
        ui.glib.idle_add.call_args.args[0]()
        activate(current)
        self.assertEqual(self.i.browser.start.call_count, 2)

    def test_first_click_after_hidden_release(self):
        ui, render, activate, callbacks = self.rendered_link()
        click = ui.gtk.GestureClick.return_value
        gesture = dict(call.args for call in click.connect.call_args_list)
        self.w.win.add_controller.assert_called_once_with(click)
        for x in (10, 35):
            gesture["pressed"](click, 1, 10, 20)
            callbacks["unmap"](self.label)
            if x == 10:
                current = self.move_and_render(render)
            else:
                current = render()
            # The label itself gets no release after unmap. The window does.
            gesture["released"]()
            activate(current)
            self.i.browser.start.assert_not_called()
            ui.glib.idle_add.call_args.args[0]()
            gesture["pressed"](click, 1, x, 20)
            gesture["released"]()
            activate(current)
            self.i.browser.start.assert_called_once_with(LINK)
            self.i.browser.start.reset_mock()
            ui.glib.idle_add.call_args.args[0]()
        click.set_state.assert_not_called()

    def test_keyboard_after_release_and_unmap(self):
        ui, render, activate, callbacks = self.rendered_link()
        click = ui.gtk.GestureClick.return_value
        gesture = dict(call.args for call in click.connect.call_args_list)
        gesture["pressed"](click, 1, 10, 20)
        gesture["released"]()
        callbacks["unmap"](self.label)
        current = render()
        activate(current)
        self.i.browser.start.assert_not_called()
        ui.glib.idle_add.call_args.args[0]()
        activate(current)
        self.i.browser.start.assert_called_once_with(LINK)

    def test_cancel_late_idle_and_keyboard(self):
        ui, render, activate, callbacks = self.rendered_link()
        click = ui.gtk.GestureClick.return_value
        gesture = dict(call.args for call in click.connect.call_args_list)
        previous = render()
        gesture["pressed"](click, 1, 10, 20)
        gesture["cancel"]()
        late = ui.glib.idle_add.call_args.args[0]
        gesture["pressed"](click, 1, 10, 20)
        callbacks["unmap"](self.label)
        current = self.move_and_render(render)
        late()
        activate(current)
        gesture["unpaired-release"]()
        ui.glib.idle_add.call_args.args[0]()
        activate(previous)
        self.label.get_mapped.return_value = False
        activate(current)
        self.label.get_mapped.return_value = True
        self.i.allowed.return_value = False
        activate(current)
        self.i.browser.start.assert_not_called()
        self.i.allowed.return_value = True
        activate(current)
        self.i.browser.start.assert_called_once_with(LINK)

    def pointer(self):
        ui, render, activate, callbacks = self.rendered_link()
        click = ui.gtk.GestureClick.return_value
        gesture = dict(call.args for call in click.connect.call_args_list)
        ui.gtk.accelerator_get_default_mod_mask.return_value = 7
        click.get_current_event_state.return_value = 0
        click.set_state.return_value = True
        self.label.get_selection_bounds.return_value = (False, 0, 0)
        self.label.get_current_uri.return_value = None
        self.label.get_layout_offsets.return_value = (4, 5)
        self.w.win.translate_coordinates.return_value = (9, 11)
        ui.pango.SCALE = 1024
        layout = self.label.get_layout.return_value
        layout.xy_to_index.return_value = (True, 5, 0)
        self.label.emit.side_effect = lambda signal, tag: callbacks[signal](self.label, tag)
        return click, gesture, callbacks, render, layout

    def test_stationary_first_click_after_switch_without_hover(self):
        click, gesture, callbacks, render, layout = self.pointer()
        gesture["pressed"](click, 1, 10, 20)
        callbacks["unmap"](self.label)
        current = self.move_and_render(render)
        gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_not_called()
        self.i.browser.start.assert_not_called()
        gesture["pressed"](click, 1, 10, 20)
        self.i.browser.start.assert_not_called()
        gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_called_once_with("activate-link", current)
        layout.xy_to_index.assert_called_with(5120, 6144)
        callbacks["activate-link"](self.label, current)  # Duplicate before idle.
        self.i.browser.start.assert_called_once_with(LINK)

    def test_hit_uses_layout_bytes_and_visible_range(self):
        prefix = "📖 中文 " + LINK + " · "
        other = "https://reading.example.org/other"
        self.label.get_text.return_value = prefix + other
        self.mutate(self.key, output=prefix + other)
        click, gesture, _, _, layout = self.pointer()
        for hit in ((False, 10, 0), (True, 0, 0), (True, len(prefix.encode()) - 1, 1)):
            layout.xy_to_index.return_value = hit
            gesture["pressed"](click, 1, 10, 20)
            gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_not_called()
        layout.xy_to_index.return_value = (True, len(prefix.encode()), 0)
        gesture["pressed"](click, 1, 10, 20)
        gesture["released"](click, 1, 10, 20)
        self.i.browser.start.assert_called_once_with(other)

    def test_stationary_requires_unmodified_single_release_and_same_hit(self):
        click, gesture, callbacks, render, layout = self.pointer()
        for case in ("drag", "cancel", "unpaired-release", "selection", "modifier",
                     "double", "reflow", "covered", "native", "unmap", "run"):
            with self.subTest(case=case):
                count = 2 if case == "double" else 1
                self.label.get_current_uri.return_value = render() if case == "native" else None
                click.get_current_event_state.return_value = int(case == "modifier")
                self.label.get_selection_bounds.return_value = (case == "selection", 0, 1)
                gesture["pressed"](click, count, 10, 20)
                self.label.get_selection_bounds.return_value = (False, 0, 0)
                if case in ("cancel", "unpaired-release"):
                    gesture[case](click)
                elif case == "unmap":
                    callbacks["unmap"](self.label)
                elif case == "run":
                    self.w.snapshot["run"] = uid()
                elif case == "reflow":
                    layout.xy_to_index.return_value = (False, 5, 0)
                elif case == "covered":
                    self.w.win.pick.return_value = None
                gesture["released"](click, count, 11 if case == "drag" else 10, 20)
                self.w.win.pick.return_value = self.label
                layout.xy_to_index.return_value = (True, 5, 0)
                self.label.emit.assert_not_called()
                click.set_state.assert_not_called()
                self.i.browser.start.assert_not_called()

    def test_gesture_owned_elsewhere_or_native_activation(self):
        click, gesture, callbacks, render, _ = self.pointer()
        current = render()
        click.set_state.return_value = False
        gesture["pressed"](click, 1, 10, 20)
        gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_not_called()
        self.i.browser.start.assert_not_called()
        click.set_state.return_value = True
        gesture["pressed"](click, 1, 10, 20)
        callbacks["activate-link"](self.label, current)
        gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_not_called()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_stationary_drag_back_and_revocation(self):
        click, gesture, _, _, _ = self.pointer()
        gesture["pressed"](click, 1, 10, 20)
        gesture["stopped"](click)
        gesture["released"](click, 1, 10, 20)
        self.label.emit.assert_not_called()
        gesture["pressed"](click, 1, 10, 20)
        self.i.allowed.return_value = False
        gesture["released"](click, 1, 10, 20)
        self.i.browser.start.assert_not_called()

    def test_open_once(self):
        finish = self.request()
        finish()
        finish()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_previous_turn_and_clipped_url(self):
        self.mutate(self.key, output=LINK + "/more")
        self.request()()
        self.i.browser.start.assert_not_called()
        self.mutate(self.owner[3], output=LINK)
        self.request(self.owner[3])()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_switch(self):
        finish = self.request()
        self.w.generation += 1
        finish()
        self.i.browser.start.assert_not_called()

    def test_changed_run(self):
        finish = self.request()
        self.w.snapshot["run"] = uid()
        finish()
        self.i.browser.start.assert_not_called()

    def test_superseded(self):
        old = self.request()
        new = self.request()
        old()
        self.i.browser.start.assert_not_called()
        new()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_revoked(self):
        self.fixture.move_to_project(self)
        self.w.project = self.w.snapshot["projectID"] = self.grant
        self.i.bound = self.owner
        finish = self.request()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        finish()
        self.i.browser.start.assert_not_called()


if __name__ == "__main__":
    unittest.main()
