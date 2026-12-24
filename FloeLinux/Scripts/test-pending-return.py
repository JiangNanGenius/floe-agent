#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Owner socket and synthetic waiting runs. No display or credentials required."""

from pathlib import Path
import runpy
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-active-return.py")))
import active_return as ar
import desktop
from store import now, uid


class Pending(unittest.TestCase):
    add = base["Return"].add
    change = base["Return"].change
    state = base["Return"].state

    def setUp(self):
        base["Return"].setUp(self)
        w = self.w
        w.inspector_open = w.compact_detail = True
        w.inspector = NS(allowed=Mock(return_value=True))
        w.review = Mock()
        self.slot = Mock()
        self.slot.get_first_child.return_value = None
        self.slot.append.side_effect = lambda b: setattr(self.slot.get_first_child, "return_value", b)

        def button(caption, run, *_):
            return NS(title=caption, click=run, get_mapped=lambda: True)

        ui = NS(box=lambda **kw: self.slot, button=button, tr=lambda en, zh: en,
                clear=lambda s: setattr(s.get_first_child, "return_value", None))
        self.pending = ar.Pending(w, ui)

    def show(self, t):
        w = self.w
        w.state = self.state()
        w.task, w.project = t["id"], None if t["grant"] == "@ordinary" else t["grant"]
        row = next(r for r in w.state["tasks"] if r["id"] == w.task)
        w.snapshot = dict(row, pendingID=row.get("activeHere"))
        self.pending.sync()
        return self.slot.get_first_child()

    def test_active_exact_card_only(self):
        for kind, personal in (("question", True), ("approval", False)):
            t = self.add(kind, personal=personal)
            b = self.show(t)
            self.assertEqual(b.title, kind.title())
            b.click()
            b.click()
            self.w.review.assert_called_once()
            check = self.w.review.call_args.args[0]
            self.assertTrue(check(self.state()))
            self.assertFalse(check(self.state()))
            self.w.review.reset_mock()
            self.assertNotIn(t["id"], [r["id"] for r in ar.candidates(self.w, self.state())])
        self.w.flush.assert_not_called()
        self.w._switch.assert_not_called()

    def test_unclaimed_stopping_and_other_task(self):
        self.add("question", second=True)
        for t in (self.add("running"), self.add("question", claimed=False),
                  self.add("approval", personal=False)):
            if t["id"] in self.worker.claimed and t["phase"] == "waiting":
                self.change(t, stop=True)
            self.assertIsNone(self.show(t))

    def test_withdrawn_or_changed_after_read(self):
        for change in (dict(expires=now() - 1), dict(run=uid()), dict(phase="cancelled"),
                       dict(nextTask=uid()), dict(card=dict(pendingQuestion=dict(requestID=uid())))):
            t = self.add("question")
            self.show(t).click()
            reply = self.state()
            self.change(t, **change)
            self.assertFalse(self.w.review.call_args.args[0](reply))
        self.show(self.add("approval")).click()
        reply = self.state()
        self.root.rename(self.base / "removed")
        self.root.mkdir()
        self.assertFalse(self.w.review.call_args.args[0](reply))

    def test_claim_and_permission(self):
        t = self.add("approval")
        b = self.show(t)
        b.click()
        self.worker.claimed.clear()
        self.assertFalse(self.w.review.call_args.args[0](self.state()))
        self.worker.claimed.add(t["id"])
        b.click()
        reply = self.state()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.assertFalse(self.w.review.call_args.args[0](reply))

    def test_layout_and_old_button(self):
        w = self.w
        b = self.show(self.add("question"))
        w.inspector.allowed.return_value = False
        b.click()
        w.review.assert_not_called()
        w.inspector.allowed.return_value = True
        b.click()
        check = w.review.call_args.args[0]
        self.pending.clear()
        self.pending.sync()
        b.click()
        w.review.assert_called_once()
        self.assertFalse(check(self.state()))
        w.compact_detail = False
        w.feed, w.actions = Mock(), Mock()
        w.feed.get_height.return_value = 200
        bounds = Mock()
        bounds.get_height.return_value = 40
        w.actions.compute_bounds.return_value = True, bounds
        for pos, hidden in [(160, False), (161, True), (-3, True), (0, False)]:
            bounds.get_y.return_value = pos
            self.pending.sync()
            self.assertEqual(bool(self.pending.key), hidden)

    def test_late_modal_and_navigation(self):
        w = self.w
        t = self.add("question")
        for k, v in (("closed", True), ("page", "files"), ("generation", 12), ("task", uid()),
                     ("project", self.second), ("inspector_open", False), ("temp", object())):
            self.show(t).click()
            old = getattr(w, k)
            setattr(w, k, v)
            self.assertFalse(w.review.call_args.args[0](w.state), k)
            setattr(w, k, old)

    def test_real_review_read_does_not_resolve(self):
        w = self.w
        self.show(self.add("question"))
        w.modal = Mock()
        w.call = Mock(side_effect=[{"task": w.task}, w.state])
        desktop.Window.review(w, lambda state: False)
        self.deliver()
        self.assertEqual([c.kwargs["action"] for c in w.call.call_args_list], ["pending", "desktop"])
        w.modal.assert_not_called()


if __name__ == "__main__":
    unittest.main()
