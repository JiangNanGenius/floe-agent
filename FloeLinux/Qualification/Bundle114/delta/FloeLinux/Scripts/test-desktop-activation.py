#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Private synthetic files and a synchronous stand-in for GApplication. No session bus."""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop as desk


class BusError(Exception):
    pass


class Activation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.root = self.state("synthetic owner")
        self.here = self.bundle("current")
        self.bus = Mock()
        self.apps = []
        self.windows = []
        self.owners = {}
        self.gio = NS(ApplicationFlags=NS(FLAGS_NONE=0, NON_UNIQUE=32),
                      DBusCallFlags=NS(NO_AUTO_START=1), BusType=NS(SESSION=2),
                      bus_get_sync=Mock(return_value=self.bus))
        self.factory = Mock(side_effect=self.open)
        self.overrides = NS(language="en", theme="dark", state_root=self.root)
        self.startup = self.before_run = None
        self.bus.call_sync.side_effect = self.forward
        self.enter(patch.dict(os.environ, {"DISPLAY": ":91", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/fake"},
                              clear=True))
        self.enter(patch.multiple(desk, create=True, HERE=self.here, Window=self.factory, ui=None,
                                  zh=False, gio=self.gio, glib=NS(Error=BusError, Variant=lambda *v: v),
                                  gtk=NS(Application=self.application,
                                         Window=NS(list_toplevels=lambda: self.windows))))

    def enter(self, context):
        context.start()
        self.addCleanup(context.stop)

    def state(self, name):
        root = self.base / name
        root.mkdir(mode=0o700)
        for leaf, data in (("identity", bytes(32)), ("devices.sqlite3", b"synthetic")):
            (root / leaf).write_bytes(data)
            (root / leaf).chmod(0o600)
        return root

    def bundle(self, name):
        here = self.base / name / "Desktop"
        here.mkdir(parents=True)
        for file in (here / "desktop.py", here.parent / "floe-linux-core", here.parent / "FloeCoreHost"):
            file.write_bytes(b"fixture only")
        return here

    def application(self, *, application_id, flags):
        app = NS(name=application_id, flags=flags, remote=False)

        def connect(signal, callback):
            self.assertEqual(signal, "activate")
            app.activate = lambda: callback(app)

        def register(cancel):
            self.assertIsNone(cancel)
            app.remote = self.owners.setdefault(application_id, app) is not app
            return True

        def run(argv):
            self.assertEqual(argv, [])
            self.assertFalse(app.remote)
            if self.before_run:
                callback, self.before_run = self.before_run, None
                callback()
            app.activate()
            return 0

        app.connect, app.register, app.run = connect, register, run
        app.get_is_remote = lambda: app.remote
        self.apps.append(app)
        return app

    def forward(self, name, path, interface, action, value, reply, flags, limit, cancel):
        self.assertRegex(name, r"^org\.floeagent\.Workbench\.s[0-9a-f]{64}$")
        self.assertEqual(path, "/" + name.replace(".", "/"))
        self.assertEqual((interface, action, value), ("org.freedesktop.Application", "Activate",
                                                      ("(a{sv})", ({},))))
        self.assertEqual((reply, flags, limit, cancel), (None, 1, 5000, None))
        self.owners[name].activate()

    def top(self, app, parent=None, *, modal=True, visible=True, active=False):
        w = Mock()
        w.get_application.return_value = app
        w.get_visible.return_value = visible
        w.is_active.return_value = active
        w.get_modal.return_value = modal
        w.get_transient_for.return_value = parent
        self.windows.append(w)
        return w

    def open(self, app, args):
        if self.startup:
            callback, self.startup = self.startup, None
            callback()
        return NS(win=self.top(app, modal=False), closed=False, busy=True, composing=True,
                  generation=7, project=object(), task=object(), run=object(), edit={"content": "写到这里"},
                  files=["draft.txt"], selection=(6, 1), temp=None, send=Mock(), refresh=Mock(),
                  approve=Mock(), flush=Mock(), close=Mock())

    def launch(self):
        self.assertEqual(desk._run_workbench(self.overrides), 0)
        return desk.ui

    def test_second_caller_after_election_before_local_activate(self):
        self.before_run = self.launch
        first = self.launch()
        self.assertEqual([app.remote for app in self.apps], [False, True])
        self.assertEqual(self.factory.call_count, 1)
        self.assertIs(first.win.get_application(), self.apps[0])
        first.win.present.assert_called_once_with()

    def test_repeated_launch_while_opening_and_while_busy(self):
        self.startup = self.launch
        w = self.launch()
        self.assertEqual(self.factory.call_count, 1)
        self.assertEqual(self.bus.call_sync.call_count, 1)
        self.assertFalse(w.win.present.called)
        owners = w.project, w.task, w.run, w.edit, w.files
        self.overrides.language, self.overrides.theme = None, None
        for _ in range(3):
            self.assertIs(self.launch(), w)
        self.assertEqual(len(self.owners), 1)
        self.assertEqual(w.win.unminimize.call_count, 3)
        self.assertEqual(w.win.present.call_count, 3)
        for old, new in zip(owners, (w.project, w.task, w.run, w.edit, w.files)):
            self.assertIs(old, new)
        self.assertEqual((w.edit, w.files, w.selection), ({"content": "写到这里"}, ["draft.txt"], (6, 1)))
        self.assertEqual((w.busy, w.composing, w.generation), (True, True, 7))
        for action in (w.send, w.refresh, w.approve, w.flush, w.close, w.win.grab_focus):
            action.assert_not_called()

    def test_temporary_chat(self):
        w = self.launch()
        temporary = w.temp = Mock()
        w.task = w.project = w.run = w.edit = None
        self.assertIs(self.launch(), w)
        self.assertIs(w.temp, temporary)
        self.assertEqual(temporary.mock_calls, [])
        w.win.present.assert_called_once_with()
        w.send.assert_not_called()
        w.flush.assert_not_called()

    def test_only_nested_owned_modal_is_presented(self):
        w = self.launch()
        editor = self.top(None, w.win)
        question = self.top(None, editor)
        other = self.top(None, Mock(), active=True)
        hidden = self.top(None, question, visible=False)
        self.launch()
        for item in (w.win, editor, other, hidden):
            item.present.assert_not_called()
        question.present.assert_called_once_with()
        question.get_visible.return_value = False
        self.launch()
        editor.present.assert_called_once_with()
        w.approve.assert_not_called()
        w.close.assert_not_called()

    def test_closing_or_detached_never_reopens(self):
        w = self.launch()
        w.closed = True
        self.launch()
        w.closed = False
        w.win.get_application.return_value = None
        self.launch()
        w.win.present.assert_not_called()
        self.assertEqual(self.factory.call_count, 1)

    def test_other_root_or_display_has_its_own_window(self):
        original = self.launch()
        self.overrides.state_root = self.state("second")
        self.assertIsNot(self.launch(), original)
        self.overrides.state_root = self.root
        with patch.dict(os.environ, {"DISPLAY": ":92"}):
            self.assertIsNot(self.launch(), original)
        self.assertEqual(len(self.owners), 3)
        self.launch()
        original.win.present.assert_called_once_with()

    def test_upgraded_bundle_and_rollback(self):
        old = self.launch()
        with patch.object(desk, "HERE", self.bundle("next")):
            new = self.launch()
            self.assertIsNot(old, new)
            self.launch()
            new.win.present.assert_called_once_with()
        self.launch()
        old.win.present.assert_called_once_with()
        self.assertEqual(self.factory.call_count, 2)
        exe = self.here.parent / "floe-linux-core"
        exe.rename(self.base / "previous")
        exe.write_bytes(b"replacement")
        self.apps[0].activate()
        self.assertEqual(old.win.present.call_count, 1)
        self.assertIsNot(self.launch(), old)

    def test_original_owner_invalid_during_delivery(self):
        for name in ("identity", "devices.sqlite3"):
            with self.subTest(name=name):
                w = self.launch()
                path = self.root / name
                path.rename(self.base / name)
                path.write_bytes(bytes(32))
                path.chmod(0o600)
                self.apps[-1].activate()
                w.win.present.assert_not_called()
        w = self.launch()
        self.root.rename(self.base / "held")
        self.state(self.root.name)
        self.apps[-1].activate()
        w.win.present.assert_not_called()

    def test_no_bus_or_unverified_owner_is_standalone(self):
        with patch.dict(os.environ, {"DBUS_SESSION_BUS_ADDRESS": ""}):
            first = self.launch()
            self.apps[-1].activate()
            first.win.present.assert_called_once_with()
        with patch.dict(os.environ, {"DBUS_SESSION_BUS_ADDRESS": "unix:path=/fake;autolaunch:"}):
            self.launch()
        self.gio.bus_get_sync.assert_not_called()
        self.gio.bus_get_sync.side_effect = BusError()
        self.launch()
        self.gio.bus_get_sync.side_effect = None
        self.root.chmod(0o755)
        self.launch()
        self.root.chmod(0o700)
        identity = self.root / "identity"
        identity.rename(self.base / "held")
        identity.symlink_to(self.base / "held")
        self.launch()
        self.assertTrue(all(a.flags == 32 and a.name == "org.floeagent.Workbench" for a in self.apps))
        self.assertEqual(len(self.owners), 0)
        self.bus.call_sync.assert_not_called()

    def test_ambiguous_delivery_does_not_launch_or_retry(self):
        self.launch()
        self.bus.call_sync.side_effect = BusError()
        with self.assertRaises(SystemExit):
            self.launch()
        self.assertEqual(self.factory.call_count, 1)
        self.assertEqual(self.bus.call_sync.call_count, 1)


if __name__ == "__main__":
    unittest.main()
