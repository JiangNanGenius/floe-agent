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
        press(buttons[-1])
        window.call.assert_called_with(action="skills", mode="remove", id="notes", revision="r1")
        detail.close.assert_called_once()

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
