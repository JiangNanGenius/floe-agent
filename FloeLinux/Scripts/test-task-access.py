#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local task consent, real Store, Worker and optional GTK entry point."""
import os
import runpy
import sys
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
import agent
from desktop_ops import binding
import models
import task_access as access
import workbench
from store import Store, Reject, uid


class Consent(unittest.TestCase):
    setUp = base["Modes"].setUp
    start = base["Modes"].start
    call = base["Modes"].call
    read = base["Modes"].read
    native = base["Modes"].native

    def pending(self):
        with self.store.tx() as db:
            return access.draft(db, binding(self.store, db, self.grant), models.current(db)["binding"])

    def active(self, task):
        with Store(self.store.root).tx() as db:
            t = workbench.get_task(self.store, db, task["id"])
            return access.revision(db, t, agent.execution_access(self.store, db, t))

    def test_ticket_is_local_and_single_use(self):
        with self.assertRaises(Reject):
            self.start(desktopConsent=uid())
        ticket = self.pending()
        with self.assertRaises(Reject):
            self.start("chat", desktopConsent=ticket)
        a = self.start(desktopConsent=ticket)
        self.assertTrue(self.active(a))
        self.assertTrue(self.read(a)["fullAccess"])
        with self.assertRaises(Reject):
            self.start(desktopConsent=ticket)
        self.assertIsNone(self.active(self.start()))
        self.assertNotIn(ticket, str(self.native(action="desktop")))

    def test_draft_cancel(self):
        token = self.pending()
        with self.store.tx() as db:
            access.discard(db, token)
        with self.assertRaises(Reject):
            self.start(desktopConsent=token)

    def test_continuation_and_revocation(self):
        a = self.start(desktopConsent=self.pending())
        self.assertTrue(self.worker.next_task())
        b = self.call("follow", task=a["id"], run=a["run"], text="next", operationID=uid())
        old = self.active(a)
        self.assertEqual(self.active(b), old)
        with self.store.tx() as db:
            t = workbench.get_task(self.store, db, b["id"])
            g = agent.execution_access(self.store, db, t)
            for key in ("ordinary", "source", "webOrigin", "scheduledTurn", "goal", "sourcePlan"):
                self.assertIsNone(access.revision(db, dict(t, **{key: True}), g))
            self.assertIsNone(access.revision(db, dict(t, peer="remote"), g))
            self.assertIsNone(access.revision(db, t, dict(g, files=False)))
            access.set_task(db, t, g, old, False)
            with self.assertRaises(Reject):
                access.set_task(db, t, g, old, True)
        self.assertIsNone(self.active(a))
        self.assertIsNone(self.active(b))
        self.assertNotIn("fullAccess", self.read(b))

    def test_guard(self):
        stop = threading.Event()
        with self.store.tx() as db:
            guard = access.guard(db)
        self.assertEqual(guard["method"], "confirm")
        def verify(expected, password="", scan=False, **opts):
            return access.authorize(self.store, expected, password, lambda _: scan, stop, **opts)
        secret = uid()
        self.assertTrue(verify(guard, change="password", new_password=secret))
        self.assertNotIn(secret.encode(), self.store.path.read_bytes())
        with self.assertRaises(Reject):
            verify(guard)
        with self.store.tx() as db:
            private = access.guard(db)
        self.assertTrue(verify(private, secret))
        self.assertFalse(verify(private, uid(), change="confirm"))
        with self.assertRaises(Reject):
            verify(private, secret)
        with self.store.tx() as db:
            self.assertEqual(access.guard(db), private)
            db.execute("UPDATE desktop_owner_guard SET until=0")
        self.assertTrue(verify(private, secret, True, change="fingerprint"))
        with self.store.tx() as db:
            finger = access.guard(db)
        self.assertTrue(verify(finger, scan=True))
        self.assertFalse(verify(finger, change="confirm"))
        with self.store.tx() as db:
            self.assertEqual(access.guard(db), finger)
            db.execute("UPDATE desktop_owner_guard SET until=0")
        stop.set()
        with self.assertRaises(Reject):
            verify(finger, scan=True)

    def test_exact_risk(self):
        for cmd in ("pwd", "ls", "ls -lh", "ls -l", "cat read.txt", "wc t1"):
            self.assertEqual(access.low_risk(cmd), cmd.split())
        for cmd in ("touch file", "ls -R", "cat .env", "wc ../file", "ls /", "make", "cat secret.txt",
                    "pwd\n", "ls; pwd", "cat -", "cat a | wc", "ls > a", "cat a b", "cat a/b"):
            self.assertIsNone(access.low_risk(cmd))

    def test_write_still_waits(self):
        t = self.start(prompt="review", desktopConsent=self.pending())
        worker = threading.Thread(target=self.worker.next_task, daemon=True)
        worker.start()
        try:
            until = time.monotonic()+5
            while time.monotonic() < until:
                card = self.native(action="pending", task=t["id"])
                if card:
                    break
                time.sleep(.03)
            approval = card["card"]["pendingApproval"]
            self.assertEqual(approval["toolName"], "files.create")
            workbench.resolve(self.store, dict(task=t["id"], run=t["run"], id=uid(),
                                               call=approval["callID"], decision="deny"), None)
            worker.join(5)
            self.assertEqual(self.read(t)["status"], "completed")
            self.assertFalse((self.root/"review.txt").exists())
        finally:
            self.stop.set()
            worker.join(5)

    def test_local_listing_without_shell(self):
        folder = self.root / "docs"
        folder.mkdir()
        (folder / "public.txt").write_text("local")
        (folder / "secret.txt").write_text("private")
        engine = base["ENGINE"].replace('if prompt == "review":', """
    if prompt in ("manual", "auto"):
        assert "exec.shell" not in names
        assert call(21, "files.list", folder="../docs")["error"]
        assert call(22, "files.list", folder="other")["error"]
        result = call(23, "files.list", folder="docs")
        assert not result["error"] and "public.txt" in result["text"] and "secret.txt" not in result["text"]
    if prompt == "review":""")
        self.engine.write_text("#!/usr/bin/env python3\n"+engine)
        with patch.object(agent, "sandbox_binary", return_value=None):
            a = self.start(prompt="manual")
            b = self.start(prompt="auto", desktopConsent=self.pending())
            for task in (a, b):
                worker = threading.Thread(target=self.worker.next_task, daemon=True)
                worker.start()
                try:
                    deadline = time.monotonic()+5
                    while worker.is_alive() and time.monotonic() < deadline:
                        card = self.native(action="pending", task=task["id"])
                        if card:
                            self.assertIs(task, a)
                            approval = card["card"]["pendingApproval"]
                            self.assertEqual((approval["toolName"], approval["path"], approval["changesState"]),
                                             ("files.list", "docs", False))
                            workbench.resolve(self.store, dict(task=a["id"], run=a["run"], id=uid(),
                                                               call=approval["callID"], decision="allow"), None)
                            break
                        worker.join(.05)
                    worker.join(4)
                    self.assertFalse(worker.is_alive())
                    self.assertEqual(self.read(task)["status"], "completed")
                    if task is a:
                        self.assertTrue(card)
                finally:
                    if worker.is_alive():
                        self.stop.set()
                        worker.join(4)

    def test_dispatch(self):
        engine = base["ENGINE"].replace('if prompt == "review":', '''
    if prompt == "inspect":
        assert "exec.shell" in names
        assert call(30,"exec.shell",command="touch file")["error"]
        assert call(31,"exec.shell",command="cat read.txt",risk="low")["error"]
        assert call(32,"exec.shell",command="pwd")["text"].strip()=="exit=0\\n/project"
    if prompt == "restricted":
        assert "exec.shell" not in names
        assert call(33,"exec.shell",command="pwd")["error"]
    if prompt == "review":''')
        self.engine.write_text("#!/usr/bin/env python3\n"+engine)
        a = self.start(prompt="inspect", desktopConsent=self.pending())
        b = self.start(prompt="restricted")
        with patch.object(agent, "sandbox_binary", return_value="/usr/bin/bwrap"), \
                patch.object(agent, "shell", return_value="exit=0\n/project\n") as run:
            for t in (a, b):
                self.assertTrue(self.worker.next_task())
                self.assertEqual(self.read(t)["status"], "completed")
            run.assert_called_once()
            self.assertTrue(run.call_args.kwargs["inspection"])

    @unittest.skipUnless(os.getenv("FLOE_TEST_GTK"), "requires GTK display")
    def test_permissions_entry(self):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"Desktop"))
        import desktop as ui
        import gi
        gi.require_version("Gtk", "4.0")
        from gi.repository import Gtk, Gdk, GLib, Pango
        Gtk.init()
        ui.gtk, ui.gdk, ui.glib, ui.pango = Gtk, Gdk, GLib, Pango
        t = self.start()
        for ui.zh in (True, False):
            w = object.__new__(ui.Window)
            w.win, w.banner = Gtk.Window(), Gtk.Label()
            w.win.present()
            w.root, w.task, w.project, w.state = self.store.root, t["id"], self.grant, self.native(action="desktop")
            w.state["readOnlyCommands"] = True
            w.generation, w.snapshot, w.task_mode, w.page = 1, t, "agent", "task"
            w.busy = w.temp = w.closed = w.edit = False
            from unittest.mock import Mock
            w.pending_return = w.running = w.inspector = Mock()
            w.goals = Mock(creating=False)
            w.async_call, w.refresh = lambda work, done: done(work()), Mock()

            def click(en, cn):
                def widgets(widget):
                    yield widget
                    child = widget.get_first_child()
                    while child:
                        yield from widgets(child)
                        child = child.get_next_sibling()
                for top in Gtk.Window.list_toplevels():
                    if top.get_visible():
                        for item in widgets(top):
                            if isinstance(item, Gtk.Button) and item.get_tooltip_text() == ui.tr(en, cn):
                                self.assertTrue(item.get_sensitive())
                                item.emit("clicked")
                                return
                self.fail(en)
            try:
                w.policy_details()
                click("Enable Full Access…", "开启完全访问…")
                click("Cancel", "取消")
                self.assertIsNone(self.active(t))
                click("Enable Full Access…", "开启完全访问…")
                click("Enable for this task", "仅对此任务开启")
                self.assertTrue(self.active(t))
                w.policy_details()
                click("Turn off Full Access", "关闭完全访问")
                self.assertIsNone(self.active(t))
            finally:
                w.win.destroy()


if __name__ == "__main__":
    unittest.main()
