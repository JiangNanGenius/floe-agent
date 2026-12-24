#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Static settings allowlist and routing. Gtk exercised separately in the package."""

from pathlib import Path
import sys, unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
from settings_search import Search, ITEMS, matches


class SearchTests(unittest.TestCase):
    def setUp(self):
        self.keys = {row[0] for row in ITEMS}
        self.assertEqual(len(self.keys), len(ITEMS))

    def test_names_and_aliases(self):
        for key, idx, en, zh, _ in ITEMS:
            self.assertIn(idx, range(4))
            for name in (en, zh):
                self.assertIn(key, matches(name, self.keys))
        for key, words in {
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
        view.dialog = view.selector = Mock()
        view.entry = Mock()
        view.selector.get_selected.return_value = 1
        control = Mock()
        view.targets = {"web": control}
        view.can_leave = Mock(return_value=False)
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
        view.selector.set_selected.assert_not_called()
        view.dialog.add_tick_callback.assert_not_called()
        control.set_active.assert_not_called()

    def test_hit_only_navigates(self):
        view = Search.__new__(Search)
        view.dialog = view.selector = Mock()
        view.entry = Mock()
        view.selector.get_selected.return_value = 1
        view.panels = [Mock()] * 4
        view.can_leave = lambda: True
        control = Mock()
        view.targets = {"web": control}
        view.buttons = [Mock()]
        view.go("web", 0, view.buttons[0])
        view.selector.set_selected.assert_called_once_with(0)
        view.dialog.add_tick_callback.assert_called_once()
        for action in ("activate", "set_active", "grab_focus", "emit", "set_text"):
            getattr(control, action).assert_not_called()


if __name__ == "__main__":
    unittest.main()
