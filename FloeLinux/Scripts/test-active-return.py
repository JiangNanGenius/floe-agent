#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner-only cases for the GTK running task shortcut."""

from pathlib import Path
import runpy
from functools import cache
import socket
import threading
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
import active_return as ar
import desktop
import host
import tasks
import workbench as wb
from store import encode, now, uid


class Return(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        self.server = host.Host.__new__(host.Host)
        self.server.store, self.server.worker = self.store, self.worker
        self.server.stop, self.server.temporary_epoch = threading.Event(), uid()
        self.w = NS(
            page="task",
            project=None,
            task=None,
            snapshot=None,
            generation=0,
            temp=None,
            composing=False,
            busy=False,
            closed=False,
            art=None,
            edit={"operationID": uid()},
            reader=NS(origin=None),
            inspector_open=False,
            compact_detail=False,
            selection=NS(editing=False),
            flush=Mock(return_value=True),
            scope_available=desktop.Window.scope_available,
            root=self.store.root,
            _switch=Mock(),
            refresh=Mock(),
            header=Mock(),
        )
        self.nav = ar.Shortcut.__new__(ar.Shortcut)
        self.nav.w, self.nav.menu, self.nav.request = self.w, None, None
        self.w.call = Mock(side_effect=self.state)
        def queue(work, finish):
            result = cache(work)
            self.deliver = lambda: finish(result())

        self.w.async_call = queue

    def state(self, action="desktop"):
        self.assertEqual(action, "desktop")
        left, right = socket.socketpair()
        with left, right:
            left.settimeout(2)
            left.sendall(encode(dict(action=action)))
            left.shutdown(socket.SHUT_WR)
            self.server.local_request(right, threading.Semaphore())
            return host.read_local(left)

    def add(self, kind="running", second=False, personal=False, claimed=True):
        with self.store.tx() as db:
            grant = self.second if second else self.grant
            project = db.execute("SELECT project FROM grants WHERE grantID=?", (grant,)).fetchone()[0]
            if personal:
                grant = project = "@ordinary"
            t = wb.queued_task(db, project, grant, "check", "agent", "model", personal)
            t["phase"] = kind
            if kind in ("question", "approval"):
                card = (
                    dict(pendingQuestion=dict(requestID=uid()))
                    if kind == "question"
                    else dict(pendingApproval=dict(callID=uid()))
                )
                t.update(phase="waiting", card=card, expires=now() + 240)
            tasks.save(db, t)
            if claimed:
                self.worker.claimed.add(t["id"])
            return t

    def rows(self):
        self.w.state = self.state()
        options = ar.candidates(self.w, self.w.state)
        self.nav.fingerprint = tuple(map(ar.identity, options))
        return options

    def change(self, t, **kw):
        t.update(kw)
        with self.store.tx() as db:
            tasks.save(db, t)

    def test_live_owner_priority_and_same_thread(self):
        self.add("running", claimed=False)
        self.add("queued", claimed=False)
        running = self.add()
        question = self.add("question", second=True)
        self.assertEqual([t["id"] for t in self.rows()], [question["id"], running["id"]])
        self.w.task = running["id"]
        self.assertEqual([t["id"] for t in self.rows()], [question["id"]])
        self.w.snapshot = dict(thread=running["id"])
        self.w.task = uid()
        self.assertEqual(len(self.rows()), 1)
        for page in ("files", "tools", "center", "creative"):
            self.w.page = page
            self.assertEqual(len(self.rows()), 2)
        self.w.temp = True
        self.assertEqual(self.rows(), [])
        self.w.temp = False
        self.server.stop.set()
        self.assertEqual(self.rows(), [])

    def test_personal_and_stream_progress(self):
        item = self.add(personal=True)
        (row,) = self.rows()
        self.nav.go(row)
        self.nav.go(row)
        self.change(item, output="delta")
        self.deliver()
        self.deliver()
        self.w._switch.assert_called_once_with(None, item["id"], True)
        self.w.call.assert_called_once_with(action="desktop")
        self.assertEqual(self.home, wb.draft(self.store, None, None))

    def test_late_and_stale(self):
        t = self.add()
        (row,) = self.rows()
        for change in (
            dict(page="tools"),
            dict(generation=2),
            dict(busy=True),
            dict(temp=True),
            dict(composing=True),
            dict(edit=dict(operationID=uid())),
        ):
            old = {k: getattr(self.w, k) for k in change}
            self.nav.go(row)
            vars(self.w).update(change)
            self.deliver()
            self.w._switch.assert_not_called()
            vars(self.w).update(old)
        self.nav.go(row)
        self.nav.cancel()
        self.deliver()
        self.w._switch.assert_not_called()
        self.nav.go(row)
        self.change(t, run=uid())
        self.deliver()
        self.w._switch.assert_not_called()
        self.assertFalse(ar.valid(self.store.root, row))

    def test_withdrawn_claim_ended_or_cancelled(self):
        t = self.add()
        (row,) = self.rows()
        self.nav.go(row)
        self.worker.claimed.clear()
        self.deliver()
        self.w._switch.assert_not_called()
        self.worker.claimed.add(t["id"])
        for state in ("cancelling", "cancelled", "completed", "interrupted", "failed"):
            self.change(t, phase=state)
            self.assertEqual(self.rows(), [])
            self.assertFalse(ar.valid(self.store.root, row))

    def test_card_identity_and_revoke_between_reply_and_navigation(self):
        t = self.add("approval")
        (row,) = self.rows()
        self.nav.go(row)
        self.change(t, card=dict(pendingApproval=dict(callID=uid())))
        self.deliver()
        self.w._switch.assert_not_called()
        (new,) = self.rows()
        self.w.call = Mock(return_value=self.w.state)
        self.nav.go(new)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.deliver()
        self.w._switch.assert_not_called()
        self.assertEqual(self.rows(), [])

    def test_expired_card_replaced_folder_and_followup(self):
        t = self.add("question")
        (row,) = self.rows()
        self.change(t, expires=now() - 1)
        self.assertFalse(ar.valid(self.store.root, row))
        self.assertEqual(self.rows(), [])
        self.change(t, expires=now() + 10, nextTask=uid())
        self.assertEqual(self.rows(), [])
        self.assertFalse(ar.valid(self.store.root, row))
        del t["nextTask"]
        self.change(t)
        self.root.rename(self.base / "original")
        self.root.mkdir()
        self.assertFalse(ar.valid(self.store.root, row))
        self.assertEqual(self.rows(), [])

    def test_unsaved_or_blocked_navigation(self):
        self.add("approval")
        (row,) = self.rows()
        self.w.flush.return_value = False
        self.nav.go(row)
        self.deliver()
        self.w._switch.assert_not_called()
        self.w.flush.return_value = True
        self.w.page = "creative"
        self.w.art = NS(pending=True)
        self.nav.go(row)
        self.assertIsNone(self.nav.request)
        self.w.page = "center"
        self.w.selection.editing = True
        self.nav.go(row)
        self.assertIsNone(self.nav.request)
        self.w.selection.editing = False
        self.nav.go(row)
        self.deliver()
        self.w._switch.assert_called_once_with(self.grant, row["id"], True)


if __name__ == "__main__":
    unittest.main()
