#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Static settings allowlist and routing. Gtk exercised separately in the package."""

from pathlib import Path
import sys, unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
from settings_search import Route, Search, ITEMS, matches


class SearchTests(unittest.TestCase):
    def setUp(self):
        self.keys = {row[0] for row in ITEMS}
        self.assertEqual(len(self.keys), len(ITEMS))

    def test_names_and_aliases(self):
        for key, idx, en, zh, _ in ITEMS:
            self.assertIn(idx, range(5))
            for name in (en, zh):
                self.assertIn(key, matches(name, self.keys))
        for key, words in {
            "skills": ["Skill Hub", "技能库", "SKILL.md"],
            "link": ["DEVICE LINK beta", "设备互联 Beta", "跨设备", "配对"],
            "web": ["Web UI", "浏览器", "ＷｅｂＵＩ"],
            "auth": ["临时密钥", "API key"],
            "model": ["模型ID", "model id"],
            "endpoint": ["服务地址", "base url"],
            "mode": ["新任务", "默认模式"],
            "storage": ["数据与存储", "storage", "Data & Storage"],
            "projects": ["文件夹", "add project"],
        }.items():
            for word in words:
                self.assertIn(key, matches(word, self.keys), word)

    def test_input_and_unavailable(self):
        for word in ("", "  ", "Lab-ALPHA", "https://127.0.0.1", "Other user's saved model", "z" * 50000):
            self.assertEqual(matches(word, self.keys), [])
        self.assertNotIn("auth", matches("临时密钥", {"models"}))
        self.assertNotIn("archive", matches("archive", {"storage"}))

    def test_no_value_access(self):
        class Target:
            def get_visible(self):
                return True

            def is_sensitive(self):
                return True

            def get_text(self):
                raise AssertionError("no reading fields")

            def get_label(self):
                raise AssertionError("no reading labels")

        view = Search.__new__(Search)
        view.targets = {"models": Target(), "web": Target()}
        self.assertEqual(view.available(), set(view.targets))

    def test_stale_disabled_or_uncommitted(self):
        view = Search.__new__(Search)
        view.dialog = Mock()
        view.route = Route(1, 800)
        view.entry = Mock()
        control = Mock()
        view.targets = {"web": control}
        view.can_leave = Mock(return_value=False)
        view.navigate = lambda index: view.can_leave() and view.route.open(index)
        b = Mock()
        view.buttons = [b]
        view.go("web", 0, Mock())
        view.can_leave.assert_not_called()
        control.is_sensitive.return_value = False
        view.go("web", 0, b)
        view.can_leave.assert_not_called()
        control.is_sensitive.return_value = True
        view.go("web", 0, b)
        view.can_leave.assert_called_once()
        self.assertEqual(view.route.index, 1)
        view.dialog.add_tick_callback.assert_not_called()
        control.set_active.assert_not_called()

    def test_narrow_route_and_direct_provider_entry(self):
        route = Route(None, 739)
        self.assertTrue(route.rail)
        self.assertFalse(route.detail)
        route.open(0)
        self.assertFalse(route.rail)
        self.assertTrue(route.detail)
        route.back()
        self.assertTrue(route.rail)
        route = Route(1, 707)
        self.assertEqual((route.index, route.rail, route.detail), (1, False, True))
        self.assertFalse(route.resize(0))
        self.assertTrue(route.resize(740))
        self.assertEqual((route.index, route.rail, route.detail), (1, True, True))
        self.assertTrue(route.resize(735))
        self.assertEqual((route.index, route.rail, route.detail), (1, False, True))
        route.back()
        route.open(2)
        self.assertEqual((route.index, route.rail, route.detail), (2, False, True))

    def test_wide_first_page(self):
        route = Route(None, 740)
        self.assertEqual((route.index, route.rail, route.detail), (0, True, True))

    def test_skill_remove_cancel_ignores_retired_buttons(self):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Device"))
        try:
            from skill_panel import Skills
        finally:
            sys.path.pop(0)

        ui, window, flow, detail = Mock(), Mock(), Mock(), Mock()
        flow.push.return_value = detail, Mock()
        ui.tr.side_effect = lambda en, zh: en
        actions = ui.box.return_value
        buttons = []
        actions.append.side_effect = buttons.append
        ui.button.side_effect = lambda *a, **k: Mock()
        ui.clear.side_effect = lambda box: buttons.clear()

        def press(button):
            button.get_parent.return_value = actions if button in buttons else None
            button.connect.call_args.args[1](button)

        row = dict(id="notes", digest="abc", enabled=False, revision="r1")
        window.call.return_value = dict(row, source="sample")
        window.async_call.side_effect = lambda read, done: done(read())
        panel = Skills.__new__(Skills)
        panel.window, panel.ui, panel.flow = window, ui, flow
        panel.add = Mock()
        panel.loading = panel.saving = False
        panel.items = [row]
        panel.actions = {}
        panel.active = lambda: True
        panel.open(row)
        press(buttons[-1])
        cancel, old_remove = buttons
        cancel.grab_focus.assert_called_once()
        self.assertTrue(detail.step_back())
        buttons[-1].grab_focus.assert_called_once()
        press(buttons[-1])
        press(old_remove)
        press(cancel)
        self.assertEqual(window.call.call_count, 1)
        window.call.return_value = dict(skills=[])
        press(buttons[-1])
        window.call.assert_called_with(action="skills", mode="remove", id="notes", revision="r1")
        self.assertEqual(panel.items, [])
        detail.close.assert_called_once()

    def skill_list(self, mapped=False):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Device"))
        try:
            from skill_panel import Skills
        finally:
            sys.path.pop(0)

        ui, window = Mock(), Mock()
        window.state = dict(localSkills=True)
        flow = Mock(page_escape={}, details=[])
        flow.dialog.get_focus.return_value = None
        ui.tr.side_effect = lambda en, zh: en
        ui.box.side_effect = lambda *a, **k: Mock()
        ui.button.side_effect = lambda title, callback, *a: Mock(invoke=callback)
        page = Mock()
        page.get_mapped.return_value = mapped
        panel = Skills(window, ui, flow, page)
        page.get_mapped.return_value = True  # Subsequent interactions are on the visible page.
        panel.add.set_sensitive.side_effect = lambda value: setattr(panel.add.get_sensitive, "return_value", value)
        panel.query.get_text.return_value = "desk"
        panel.items = [dict(id="desk", description="test", enabled=False, revision="r1")]
        panel.return_id, panel.return_offset = "desk", -160
        return panel

    def test_skill_direct_entry_loads_once(self):
        self.skill_list(mapped=True).window.async_call.assert_called_once()
        self.skill_list(mapped=False).window.async_call.assert_not_called()

    def test_skill_refresh_interrupted_then_retry(self):
        panel = self.skill_list()
        old = panel.items[0]
        new = dict(old, revision="r2")
        panel.window.call.side_effect = [TimeoutError(), dict(skills=[new])]
        panel.load()
        read, finish = panel.window.async_call.call_args.args
        try:
            result = read()
        except TimeoutError:
            result = None  # Window.async_call maps an unhandled error to None.
        finish(result)
        self.assertEqual(panel.items, [old])
        self.assertFalse(panel.add.get_sensitive())
        panel.status.set_text.assert_called_with("Refresh failed. Showing the previous list.")
        panel.open(old)
        panel.first()
        panel.pick()
        panel.ui.gtk.FileChooserNative.new.assert_not_called()
        panel.flow.push.assert_not_called()
        self.assertEqual(panel.window.async_call.call_count, 1)
        retry = panel.actions["desk"]
        retry.grab_focus.assert_called_once()
        retry.get_parent.return_value = panel.list
        retry.translate_coordinates.return_value = (0, 1095)
        panel.viewport.get_vadjustment.return_value.get_value.return_value = 935
        panel.flow.dialog.get_focus.return_value = retry
        panel.restore.on_input()
        retry.invoke()
        retry.invoke()
        panel.flow.dialog.set_focus.assert_called_once_with(None)
        panel.flow.dialog.get_focus.return_value = None
        read, finish = panel.window.async_call.call_args.args
        finish(read())
        retry.invoke()
        self.assertEqual(panel.window.async_call.call_count, 2)
        self.assertTrue(panel.add.get_sensitive())
        self.assertEqual(panel.items, [new])
        target = panel.actions["desk"]
        target.grab_focus.assert_called_once()
        target.translate_coordinates.return_value = (0, 1159)
        panel.flow.dialog.get_focus.return_value = target
        _, current, position = panel.restore.schedule.call_args.args
        self.assertTrue(current())
        self.assertEqual(position(), 999)

    def test_skill_refresh_filter_retires_retry_and_late_response(self):
        panel = self.skill_list()
        panel.window.call.side_effect = ConnectionResetError()
        panel.load()
        read, finish = panel.window.async_call.call_args.args
        finish(read())
        old = panel.actions["desk"]
        panel.query.get_text.return_value = "other"
        panel.render(panel.query)
        old.get_parent.return_value = None
        old.invoke()
        self.assertEqual(panel.window.async_call.call_count, 1)
        self.assertEqual(panel.actions, {})
        retry = panel.list.append.call_args.args[0]
        retry.get_parent.return_value = panel.list
        retry.invoke()
        self.assertEqual(panel.window.async_call.call_count, 2)
        panel.invalidate()
        panel.window.async_call.call_args.args[1](dict(skills=[]))
        self.assertEqual(panel.items[0]["id"], "desk")
        self.assertFalse(panel.add.get_sensitive())

    def test_skill_refresh_rejection_and_lost_capability_clear_old_list(self):
        for revoked in (False, True):
            with self.subTest(revoked=revoked):
                panel = self.skill_list()
                panel.load()
                read, finish = panel.window.async_call.call_args.args
                if revoked:
                    panel.window.state = {}
                    panel.window.call.side_effect = ConnectionResetError()
                    finish(read())
                else:
                    finish(None)
                self.assertFalse(panel.add.get_sensitive())
                self.assertEqual(panel.items, [])
                self.assertEqual(panel.actions, {})
                panel.restore.schedule.assert_not_called()

    def test_hit_only_navigates(self):
        view = Search.__new__(Search)
        view.dialog = Mock()
        view.route = Route(1, 800)
        view.entry = Mock()
        view.panels = [Mock()] * 4
        view.navigate = Mock(return_value=True)
        control = Mock()
        view.targets = {"web": control}
        view.buttons = [Mock()]
        view.go("web", 0, view.buttons[0])
        view.navigate.assert_called_once_with(0)
        view.dialog.add_tick_callback.assert_called_once()
        for action in ("activate", "set_active", "grab_focus", "emit", "set_text"):
            getattr(control, action).assert_not_called()


if __name__ == "__main__":
    unittest.main()
