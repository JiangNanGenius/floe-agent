#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""No GTK, real user directory or system clock changes required."""

from datetime import datetime, timedelta, timezone
import fcntl
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
import desktop_preferences as prefs
import holiday_effects as holidays
import theme_catalog as catalog
import theme_pack as pack
import theme_scene as scene
import theme_ambient as ambient
import json
from settings_search import matches


class Holidays(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.file = self.root / "desktop-holidays.json"

    def test_real_dates(self):
        actual, fixed = catalog.calendar(catalog.resources())
        self.assertEqual((len(actual), len(fixed)), (690, 11))
        self.assertEqual(set(actual.values()), set(range(25)))
        for key, expected in {
            "20260216": 2, "20260217": 3, "20260219": 3, "20270205": 2,
            "20270206": 3, "20270208": 3, "20260405": 7, "20280528": 12,
            "20280627": None, "20281224": 21, "20261225": 22,
            "20261223": None, "20511225": 22, "20241224": 21, "20510627": None,
        }.items():
            self.assertEqual(catalog.lookup(key, catalog.resources()), expected, key)

    def test_local_midnight_and_travel(self):
        when = datetime(2028, 12, 24, 15, 59, 59, tzinfo=timezone.utc)
        for delta, hours, expected in [(0, 8, 21), (1, 8, 22), (1, -8, 21)]:
            local = (when + timedelta(seconds=delta)).astimezone(timezone(timedelta(hours=hours)))
            self.assertEqual(catalog.lookup(local.strftime("%Y%m%d"), catalog.resources()), expected)

    def test_same_day_once_and_switch(self):
        def get(**kw):
            state, played = prefs.themes(self.root, **kw)
            return state["enabled"], played
        self.assertEqual(get(), (True, False))
        self.assertFalse(self.file.exists())
        self.assertEqual(get(day="20261224"), (True, True))
        self.assertEqual(get(day="20261224"), (True, False))
        self.assertEqual(get(enabled=False), (False, False))
        self.assertEqual(get(day="20261225"), (False, False))
        self.assertEqual(get(enabled=True), (True, False))
        self.assertEqual(get(day="20261225"), (True, True))
        self.assertEqual(get(day="20261224"), (True, False))
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(self.root.iterdir()), [self.file])
        self.assertEqual(prefs.load(self.root), dict(language="system", theme="system", mode="agent"))

    def test_legacy_and_rollback(self):
        prefs.save(self.root, prefs.load(self.root), "language", "en")
        prefs.themes(self.root, enabled=False)
        old = self.file.read_bytes()
        with patch.object(os, "replace", side_effect=OSError):
            with self.assertRaises(OSError):
                prefs.themes(self.root, enabled=True)
        self.assertEqual(self.file.read_bytes(), old)
        self.assertEqual(prefs.load(self.root)["language"], "en")
        with prefs._directory(self.root) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                prefs.themes(self.root, enabled=True)

    def test_bad_records_not_overwritten(self):
        for bad in (b"[", b"{}", b'{"enabled":1,"played":[]}', b'{"enabled":true,"played":["x"]}'):
            self.file.write_bytes(bad)
            self.file.chmod(0o600)
            with self.assertRaises(prefs._ERRORS):
                prefs.themes(self.root, enabled=True)
            self.assertEqual(self.file.read_bytes(), bad)
        self.file.unlink()
        self.file.symlink_to(self.root / "missing")
        with self.assertRaises(prefs.Reject):
            prefs.themes(self.root, day="20261224")
        self.assertFalse((self.root / "missing").exists())

    def test_missing_and_modified_assets(self):
        with self.assertRaises(OSError):
            catalog.lookup("20260216", self.root)
        (self.root / "dates.csv").write_bytes(b"20260216,22\n")
        with self.assertRaises(ValueError):
            catalog.lookup("20260216", self.root)
        (self.root / "ornaments.png").write_bytes(b"malformed")
        with patch.object(catalog, "resources", return_value=self.root):
            with self.assertRaises(ValueError):
                catalog.read_asset(self.root, "ornaments.png", "bad")

    def mock_view(self):
        view = holidays.Welcome.__new__(holidays.Welcome)
        view.window = Mock(closed=False, page="task", task=None, temp=None, root=self.root)
        view.window.win.is_active.return_value = True
        view.ui = Mock()
        view.ui.glib.Error = RuntimeError
        view.settings = Mock()
        view.settings.get_property.return_value = True
        view.view, view.button, view.badge, view.layer = Mock(), Mock(), Mock(), Mock()
        view.view.get_mapped.return_value = True
        view.ribbon = Mock()
        view.dialog_ribbons = set()
        view.current = view.daily = catalog.FLOE
        view.assets = (None, None, None)
        view.tick = view.timer = 0
        view.listeners = set()
        view.play = Mock()
        return view

    def test_timer_activation_and_motion(self):
        view = self.mock_view()
        with patch.object(holidays, "local_now") as now, patch.object(scene, "images", return_value=(1, 2, None)):
            now.return_value = datetime(2026, 12, 23, 23, 59, 59, 500000)
            view.refresh()
            self.assertEqual(view.ui.glib.timeout_add.call_args.args[0], 520)
            self.assertIsNone(view.current.slot)
            view.window.win.is_active.return_value = False
            now.return_value += timedelta(milliseconds=520)
            view.wake()
            self.assertEqual(view.current.slot, 21)
            view.play.assert_not_called()
            view.window.win.is_active.return_value = True
            view.refresh()
            view.refresh()
            view.play.assert_called_once()
            now.return_value = datetime(2026, 4, 5)
            view.refresh()
            self.assertEqual(view.current.slot, 7)
            view.button.set_visible.assert_called_with(False)
            now.return_value = datetime(2026, 12, 25)
            view.settings.get_property.return_value = False
            view.refresh()
            self.assertEqual(view.current.slot, 22)
            view.button.set_visible.assert_called_with(False)
            view.play.assert_called_once()

    def test_missing_illustration(self):
        view = self.mock_view()
        with patch.object(holidays, "local_now", return_value=datetime(2026, 12, 25)):
            with patch.object(scene, "images", side_effect=OSError):
                view.refresh()
            view.layer.set_visible.assert_called_with(False)
            view.button.set_visible.assert_called_with(False)
            view.play.assert_not_called()
            self.assertFalse(self.file.exists())

    def test_styles(self):
        table = catalog.builtins(catalog.resources())
        self.assertEqual(len(table), 29)
        for index, theme in table.items():
            motion = theme.palette[-1]
            points = [holidays.position(motion, n / 100) for n in range(101)]
            self.assertEqual(len(set(points)) == 1, index == 7 or index >= 25)
            self.assertEqual(points[0], (32, -4))
            self.assertEqual(points[100], points[0])
            self.assertTrue(all(abs(x - 32) <= 4 and abs(y + 4) <= 4 for x, y in points))
            for dark in (True, False):
                css = holidays.stylesheet(theme, dark)
                self.assertIn("#" + theme.palette[dark], css)
                for unsafe in (".primary", "@define-color", "textview", ".answer", ".card", ".win-action"):
                    self.assertNotIn(unsafe, css)
            items = scene.layers(theme)
            self.assertEqual(bool(items), motion != "none")
            self.assertFalse(list(scene.samples(items, 1)))
        self.assertEqual(matches("节日自动切换", {"holiday"}), ["holiday"])
        self.assertEqual(matches("氛围特效", {"style"}), ["style"])
        self.assertEqual(matches("Theme", {"style"}), ["style"])

    def test_automatic_override_and_restore(self):
        state, _ = prefs.themes(self.root)
        self.assertEqual(set(catalog.inventory({})), {"floe","ocean","pine","amber","iris"})
        state = catalog.change(self.root, state, "20261223", "pine")
        self.assertTrue(state["enabled"])
        self.assertEqual(catalog.resolve({}, "pine", True, "20261224")[1].slot, 21)
        self.assertEqual(catalog.resolve({}, "pine", True, "20261226")[1].key, "pine")
        state = catalog.change(self.root, state, "20261224", "ocean")
        self.assertFalse(state["enabled"])
        self.assertEqual(prefs.themes(self.root)[0]["daily"], "ocean")
        self.assertEqual(catalog.resolve({}, "christmas", False, "20261224")[1], catalog.FLOE)
        with self.assertRaises(prefs.Reject):
            catalog.change(self.root, state, "20261224", "christmas")

    def test_removing_theme_requires_current_confirmation(self):
        import theme_panel
        manager = theme_panel.Manager.__new__(theme_panel.Manager)
        manager.dialog = Mock()
        manager.ui = Mock()
        manager.tr = lambda en, zh: en
        manager.state = {}
        manager.detail = Mock()
        manager.apply = Mock()
        theme = Mock()
        actions = {}
        def button(name, action, *args):
            actions[name] = action, Mock()
            return actions[name][1]

        manager.ui.button.side_effect = button

        def prompt():
            page = Mock()
            page.current.return_value = True
            page.close.side_effect = lambda: setattr(page.current, "return_value", False)
            manager.dialog.settings_flow.push.return_value = page, Mock()
            manager.confirm_remove(theme, manager.state)
            actions["Cancel"][1].grab_focus.assert_called_once()
            return actions["Remove"][0]

        old = prompt()
        actions["Cancel"][0]()
        stale = prompt()
        old()
        manager.state = {}
        stale()
        manager.apply.assert_not_called()
        confirm = prompt()
        confirm()
        confirm()
        manager.apply.assert_called_once_with(theme, remove=True)

    def test_import_duplicate_remove(self):
        raw = json.dumps(dict(format="floe-theme", version=1, id="q.test", name="Test",
                              light="#15546a", dark="#8DDBEC", primary="#176587", secondary="#58CFA4"))
        previous, _ = prefs.themes(self.root)
        key = pack.parse(raw.encode()).key
        current = catalog.change(self.root, previous, "20261223", key, raw=raw)
        self.assertEqual(catalog.resolve(current["packages"], key, False, "20261223")[0].zh, "Test")
        with self.assertRaises(prefs.Reject):
            catalog.change(self.root, previous, "20261223", key, raw=raw)
        with self.assertRaises(ValueError):
            catalog.change(self.root, current, "20261223", key, raw=raw.replace("15546a", "ffffff"))
        with patch.object(os, "replace", side_effect=OSError):
            with self.assertRaises(OSError):
                catalog.change(self.root, current, "20261223", key, remove=True)
        self.assertEqual(prefs.themes(self.root)[0], current)
        current = catalog.change(self.root, current, "20261223", key, raw=raw.replace("Test", "Next"))
        self.assertEqual(catalog.inventory(current["packages"])[key].zh, "Next")
        saved = catalog.change(self.root, current, "20261223", key, remove=True)
        self.assertEqual((saved["packages"], saved["daily"]), ({}, "floe"))

    def test_continuous_effects(self):
        table = catalog.builtins(catalog.resources())
        for i, theme in table.items():
            self.assertEqual(ambient.effect(theme, "none"), "none")
            self.assertEqual(ambient.effect(theme, "snow"), ambient.SEASONS[i] if i < 25 else "snow")
        self.assertEqual(ambient.effect(catalog.FLOE, "auto"), "none")
        self.assertEqual(ambient.effect(catalog.FLOE, "snow"), "snow")
        for name in tuple(ambient.NAMES)[2:]:
            for t in (0, 3, 18.6, 129.2):
                values = list(ambient.particles(name, 1280, 960, t, 3, 150, -100, True))
                self.assertLessEqual(len(values), 400)
                self.assertTrue(all(0 <= item[5] <= 1 for item in values))
        sample = lambda t: list(ambient.particles("snow", 920, 920, t, 2, 100, 15, False))
        self.assertNotEqual(sample(0), sample(5))
        self.assertTrue(any(p[2] > 800 for p in sample(5)))
        self.assertTrue(any(p[0] == "crystal" for p in sample(0)))
        path = base.parent / "docs/holidays/examples/snowfall/floe-theme.json"
        if path.exists():
            t = pack.parse(path.read_bytes())
            self.assertEqual(t.ambient, "snow")
            self.assertEqual(ambient.effect(t, "leaves"), "leaves")

    def test_public_vectors(self):
        path = base.parent / "docs/holidays/theme-vectors.json"
        if not path.exists():
            self.skipTest("shared source fixtures not installed")
        vectors = json.loads(path.read_text(encoding="utf-8"))
        extra = path.with_name("ambient-vectors.json")
        vectors["packages"].extend(json.loads(extra.read_text(encoding="utf-8"))["packages"])
        for entry in vectors["packages"]:
            try:
                valid = bool(pack.parse(entry["text"].encode()))
            except (ValueError, RecursionError):
                valid = False
            self.assertEqual(valid, entry["valid"], entry["case"])
        for entry in vectors["urls"]:
            try:
                result = pack.github(entry["url"])
            except ValueError:
                result = None
            self.assertEqual(result, entry["raw"])

    def test_transport_no_credentials_or_redirects(self):
        import public_page
        for status, body, accepted in ((200, b"{}", True), (302, b"{}", False), (200, b"x" * (pack.LIMIT+1), False)):
            from unittest.mock import MagicMock
            response = MagicMock()
            response.__enter__.return_value = response
            response.status = status
            response.length = None
            response.getheader.return_value = "identity"
            response.read.return_value = body
            with patch.object(public_page, "Connection") as client:
                client.return_value.getresponse.return_value = response
                if accepted:
                    self.assertEqual(pack.download("https://github.com/a/b"), body)
                else:
                    with self.assertRaises(ValueError):
                        pack.download("https://github.com/a/b")
                client.assert_called_once_with("raw.githubusercontent.com", timeout=5)
                client.return_value.request.assert_called_once_with("GET", "/a/b/HEAD/floe-theme.json",
                    headers={"Accept-Encoding":"identity", "Connection":"close"})

    def test_address(self):
        self.assertEqual(pack.github("https://github.com/a/b/"), "https://raw.githubusercontent.com/a/b/HEAD/floe-theme.json")
        for suffix in ("/../file", "/blob/main/t.json?", "/blob/main/t.json#x", "/blob/main//t.json"):
            with self.assertRaises(ValueError):
                pack.github("https://github.com/a/b" + suffix)


if __name__ == "__main__":
    unittest.main()
