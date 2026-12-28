#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Authorized disposable Linux QA only. Takes the shared vectors.tsv as its only argument."""
import base64
from concurrent.futures import ThreadPoolExecutor
import csv
import hashlib
import io
import os
from pathlib import Path
import socket
import sys
import tempfile
from threading import Event, get_ident
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(HERE / d) for d in ("Desktop", "Device", "Tools")]
import desktop
import host
import project_compare as panel
import tasks
from store import Reject, Store, uid


class Directory(unittest.TestCase):
    a, b = "a" * 64, "b" * 64

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.store = Store(self.base / "state", init=True)
        marker = self.store.root / "identity"
        marker.write_bytes(bytes(32))
        marker.chmod(0o600)
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        sock.bind(str(self.store.root / host.LOCAL))
        self.w = desktop.Window.__new__(desktop.Window)
        self.w.root, self.w.task, self.w.project = self.store.root, None, None
        with self.store.tx() as db:
            self.store.update(db, executor=True)
            for peer in (self.a, self.b):
                db.execute("INSERT INTO peers(id,address,epoch) VALUES(?,?,?)", (peer, b"{}", uid()))
        self.x, self.y, self.z = [uid(row["projectID"]) for row in vectors
                                 if row["case"] == "collision" and row["paired_context"] == "A"]

    def add(self, peer, key, name="Lab"):
        folder = self.base / key
        folder.mkdir(exist_ok=True)
        with self.store.tx() as db:
            return self.store.grant(db, peer, key, name, folder, False, False)

    def compare(self, peer, expected):
        owner = panel.bind(self.w, peer)
        flags, displayed = panel.read(self.w, owner, Event())
        self.assertTrue(panel.current(self.w, owner, flags))
        result = tasks.Tasks(self.store).handle(peer, dict(version=2, operation="directory"))
        live = [(row[0], row[1], row[2]) for flag, row in zip(flags, owner[-1]) if flag]
        self.assertTrue(live == [(p["projectID"], p["grantID"], p["name"]) for p in result["projects"]])
        self.assertTrue(displayed == expected)
        return owner, flags

    def test_shared_vectors(self):
        groups = {}
        for row in vectors:
            groups.setdefault((row["case"], row["paired_context"]), []).append(row)
        for (case, peer), batch in groups.items():
            keys = [r["projectID"] for r in batch]
            grants = keys if case == "equal-to-grant" else [uid() for _ in batch]
            if case == "duplicate":
                with self.assertRaises(Reject):
                    panel.project_codes(keys, grants)
            else:
                actual = panel.project_codes(keys, grants)
                self.assertTrue([c or "unavailable" for c in actual] ==
                                [r["expected_code_or_result"] for r in batch])
        self.assertTrue(panel.project_codes([self.x, self.y], [uid(), self.x])[0] is None)

    def test_scopes_regrant_and_filter(self):
        self.add(self.b, self.x)
        self.add(self.a, self.x)
        single = (("Lab", "1234ABCD"),)
        old = self.compare(self.a, single)
        self.add(self.a, self.z, "Other")
        self.assertFalse(panel.current(self.w, *old))
        self.compare(self.b, single)
        limited = self.compare(self.a, (("Lab", "1234ABCD-1000"), ("Other", "1234ABCD-2000")))
        self.assertTrue(panel.filtered(panel.read(self.w, limited[0], Event())[1], "laB") ==
                        [("Lab", "1234ABCD-1000")])
        self.add(self.a, self.y)
        with self.store.tx() as db:
            self.store.revoke(db, self.a, self.z)
        both = self.compare(self.a, (("Lab", "1234ABCD-1000-4000"), ("Lab", "1234ABCD-1000-4001")))
        with self.store.tx() as db:
            self.store.revoke(db, self.a, self.x)
        self.assertFalse(panel.current(self.w, *both))
        self.compare(self.a, single)
        self.add(self.a, self.x)
        self.assertFalse(panel.current(self.w, *both))
        with self.assertRaises(Reject):
            panel.read(self.w, both[0], Event())
        self.compare(self.b, single)

    def test_root_replaced_and_restored(self):
        self.add(self.a, self.x)
        self.add(self.a, self.z)
        first = self.compare(self.a, (("Lab", "1234ABCD-1000"), ("Lab", "1234ABCD-2000")))
        path = self.base / self.z
        path.rename(self.base / "held")
        path.mkdir()
        self.assertFalse(panel.current(self.w, *first))
        reduced = self.compare(self.a, (("Lab", "1234ABCD"),))
        path.rmdir()
        (self.base / "held").rename(path)
        self.assertFalse(panel.current(self.w, *reduced))

    def test_missing_identity_cancel_and_old_pair(self):
        self.add(self.a, self.x)
        saved = self.compare(self.a, (("Lab", "1234ABCD"),))
        for peer in ("", "a" * 8, "c" * 64):
            with self.assertRaises(Reject):
                panel.bind(self.w, peer)
        stop = Event()
        stop.set()
        with self.assertRaises(Reject):
            panel.read(self.w, saved[0], stop)
        with self.store.tx() as db:
            db.execute("UPDATE peers SET epoch=? WHERE id=?", (uid(), self.a))
        self.assertFalse(panel.current(self.w, *saved))
        changed = panel.bind(self.w, self.a)
        with self.store.tx() as db:
            self.store.update(db, executor=False)
            self.assertFalse(db.execute("SELECT COUNT(*) FROM tasks").fetchone()[0])
            self.assertFalse(db.execute("SELECT COUNT(*) FROM receipts").fetchone()[0])
        with self.assertRaises(Reject):
            panel.read(self.w, changed, Event())
        self.assertFalse(panel.current(self.w, changed, (True,)))

    def test_public_forms_and_collisions(self):
        twin = self.a[:8] + "1" + self.a[9:]
        near = self.b[:16] + "1" + self.b[17:]
        values = [(x, uid()) for x in (self.a, twin, self.b, near)]
        display = panel.choices(values)
        self.assertTrue([x.prefix for x in display] == [self.a[:9], twin[:9], "", ""])
        self.assertTrue(display == panel.choices(reversed(values))[::-1])
        alias = base64.b32encode(bytes.fromhex(self.a)).decode().lower().rstrip("=")
        one, = panel.choices([(self.a, uid())])
        self.assertTrue(one.shown(52) == alias[:8] and one.peer == self.a)
        # A hex display and another phone's original base32 form can share text.
        encoded = base64.b32decode("aaaaaaaa" + "b" * 43 + "a" + "====").hex()
        spell = base64.b32encode(bytes.fromhex(encoded)).decode().lower().rstrip("=")
        left, right = panel.choices([(self.a, uid()), (encoded, uid())])
        self.assertTrue(left.shown(64) == right.shown(52) == spell[:8])
        self.assertTrue(left.peer == self.a and right.peer == encoded)
        self.assertTrue(panel.bind(self.w, alias) == panel.bind(self.w, self.a))
        for invalid in ("floe-device:synthetic", self.a[:8], alias.upper()):
            with self.assertRaises(Reject):
                panel.bind(self.w, invalid)

    def test_changed_list_invalidates_old_button(self):
        self.add(self.a, self.x)
        old = panel.directory(self.w)
        first = old[1][0]
        with self.store.tx() as db:
            self.store.revoke(db, self.b)
        with self.assertRaises(Reject):
            panel.selected(self.w, old, first, Event())
        one = panel.directory(self.w)
        with self.assertRaises(Reject):
            panel.selected(self.w, one, first, Event())
        with self.store.tx() as db:
            db.execute("UPDATE peers SET epoch=? WHERE id=?", (uid(), self.a))
        with self.assertRaises(Reject):
            panel.selected(self.w, one, one[1][0], Event())

    def controls(self):
        self.w.closed = False
        ui = Mock()
        ui.tr = lambda en, zh: en
        entry, query, picker, manual, rows, nav = [Mock() for _ in range(6)]
        entry.get_text.return_value = ""
        query.get_text.return_value = ""
        ui.gtk.Entry.side_effect = (entry, query)
        widgets = iter([picker, manual, rows, nav])
        ui.box.side_effect = lambda *a, **kw: next(widgets, None) or Mock()
        buttons = {}
        def button(title, click):
            buttons[title] = click
            return Mock()
        ui.button.side_effect = button
        self.w.modal = Mock(return_value=(Mock(), Mock()))
        self.w.async_call = Mock()
        panel.show(self.w, ui, Mock(), Mock())
        refresh = ui.glib.timeout_add.call_args.args[1]
        return buttons, rows, refresh, query

    def answer(self):
        work, ready = self.w.async_call.call_args.args
        ready(work())

    def test_one_requires_choice_and_changed_list_stales_click(self):
        self.add(self.a, self.x)
        with self.store.tx() as db:
            self.store.revoke(db, self.b)
        buttons, rows, _, _ = self.controls()
        self.answer()
        self.assertEqual(self.w.async_call.call_count, 1)
        rows.append.assert_not_called()
        old = buttons["Fingerprint starts with " + self.a[:8]]
        with self.store.tx() as db:
            db.execute("UPDATE peers SET epoch=? WHERE id=?", (uid(), self.a))
        old()
        if self.w.async_call.call_count == 2:
            with self.assertRaises(Reject):
                self.w.async_call.call_args.args[0]()
            self.w.async_call.call_args.args[1](None)
        rows.append.assert_not_called()
        buttons["Refresh devices"]()
        self.answer()
        count = self.w.async_call.call_count
        old()
        self.assertEqual(self.w.async_call.call_count, count)
        buttons["Fingerprint starts with " + self.a[:8]]()
        self.answer()
        rows.append.assert_called_once()

    def test_format_switch_retires_old_click(self):
        self.add(self.a, self.x)
        buttons, rows, _, _ = self.controls()
        self.answer()
        old = buttons["Fingerprint starts with " + self.a[:8]]
        buttons["Show the other format (e.g. j2p7s4kt)"]()
        old()
        self.assertEqual(self.w.async_call.call_count, 1)
        alias = base64.b32encode(bytes.fromhex(self.a)).decode().lower().rstrip("=")
        buttons["Fingerprint starts with " + alias[:8]]()
        self.answer()
        rows.append.assert_called_once()

    def test_late_read_cannot_cross_selection(self):
        self.add(self.a, self.x)
        self.add(self.b, self.y, "Other")
        buttons, rows, _, _ = self.controls()
        self.answer()
        buttons["Fingerprint starts with " + self.a[:8]]()
        work, old = self.w.async_call.call_args.args
        prior = work()
        for _ in range(5):
            buttons["Refresh devices"]()
        self.assertEqual(self.w.async_call.call_count, 2)
        old(prior)
        rows.append.assert_not_called()
        buttons["Refresh devices"]()
        self.answer()
        buttons["Fingerprint starts with " + self.b[:8]]()
        newer, ready = self.w.async_call.call_args.args
        old(prior)
        rows.append.assert_not_called()
        reply = newer()
        self.add(self.b, self.y, "Other")
        ready(reply)
        rows.append.assert_not_called()
        self.assertEqual(self.w.async_call.call_count, 4)

    def test_512_roots_never_run_in_ui_callbacks(self):
        root = self.base / "shared"
        root.mkdir()
        with self.store.tx() as db:
            for _ in range(512):
                self.store.grant(db, self.a, uid(), "Lab", root, False, False)
        ui_thread = get_ident()
        actual = panel.verify_root
        visits = []
        def checked(path, *args):
            if Path(path) == root:
                self.assertNotEqual(get_ident(), ui_thread)
                visits.append(1)
            return actual(path, *args)
        with patch.object(panel, "verify_root", checked), patch("store.verify_root", checked), \
                ThreadPoolExecutor(max_workers=1) as pool:
            def complete():
                run, done = self.w.async_call.call_args.args
                done(pool.submit(run).result(timeout=5))
            buttons, rows, check, query = self.controls()
            complete()
            buttons["Fingerprint starts with " + self.a[:8]]()
            complete()
            self.assertEqual(rows.append.call_count, 12)
            self.assertEqual(len(visits), 1024)
            buttons["Next"]()
            query.get_text.return_value = "lab"
            dict(c.args for c in query.connect.call_args_list)["changed"]()
            self.assertEqual(len(visits), 1024)
            check()
            self.assertEqual(len(visits), 1024)
            complete()
            self.assertEqual(len(visits), 1536)

    def test_blocked_root_does_not_block_revoke_or_queue(self):
        self.add(self.a, self.x)
        scope = panel.bind(self.w, self.a)
        entered, release = Event(), Event()
        actual = panel.verify_root

        def slow(path, *args):
            if Path(path) == self.base / self.x:
                entered.set()
                self.assertTrue(release.wait(4))
            return actual(path, *args)

        self.w.async_call = Mock()
        expired, draining, done = Mock(), Mock(), Mock()
        job = panel.Pending(self.w, lambda: True, expired, draining)
        with ThreadPoolExecutor(max_workers=1) as pool, patch("store.verify_root", slow):
            job.start(lambda stop: panel.verified(self.w, scope, stop), done, fresh=True)
            work, finish = self.w.async_call.call_args.args
            future = pool.submit(work)
            try:
                self.assertTrue(entered.wait(2))
                with self.store.tx(timeout=0) as db:
                    self.store.revoke(db, self.a, self.x)
                self.assertFalse(job.valid())
                expired.assert_called_once()
                self.assertFalse(future.done())
                second = panel.Pending(self.w, lambda: True, expired, draining)
                for _ in range(4):
                    second.start(lambda _: None, done, fresh=True)
                self.assertEqual(draining.call_count, 4)
                self.assertEqual(self.w.async_call.call_count, 1)
            finally:
                release.set()
            with self.assertRaises(Reject):
                future.result(timeout=2)
            finish(None)
            done.assert_not_called()
            self.assertIsNone(self.w._project_probe)

    def test_stale_row_and_library_change(self):
        self.add(self.a, self.x)
        first = self.compare(self.a, (("Lab", "1234ABCD"),))
        with self.store.tx() as db:
            self.store.revoke(db, self.a, self.x)
        self.add(self.a, self.x)
        self.assertFalse(panel.current(self.w, *first))
        again = self.compare(self.a, (("Lab", "1234ABCD"),))
        self.w.project = uid()
        self.assertFalse(panel.current(self.w, *again))
        self.w.project = None
        self.w.root = self.base / "elsewhere"
        self.assertFalse(panel.current(self.w, *again))


if __name__ == "__main__":
    assert __debug__ and sys.platform == "linux" and sys.flags.isolated and sys.dont_write_bytecode
    assert os.environ.get("FLOE_DISPOSABLE_QA") == "1" and os.geteuid() != 0 and len(sys.argv) == 2
    data = Path(sys.argv.pop()).read_bytes()
    assert hashlib.sha256(data).hexdigest() == "ff97a0d9ef66c7fc7f81940915a2aea0b3b44e411dbce0806489cf5221e199df"
    vectors = list(csv.DictReader(io.StringIO(data.decode("utf-8")), delimiter="\t"))
    assert len(vectors) == 17
    unittest.main(failfast=True)
