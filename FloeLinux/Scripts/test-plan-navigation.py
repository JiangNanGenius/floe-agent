#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native plan UI transport: no draft data, automatic retries or cross-project jumps."""

from pathlib import Path
import sys
import unittest

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
from plan_execution import action, presentation_key, resolve
from store import Reject, uid


class Navigation(unittest.TestCase):
    def setUp(self):
        self.plan = dict(id=uid(), run=uid(), taskMode="plan", projectID=uid(), status="completed",
                         canExecutePlan=True, plan="Check dates", planRevision="opaque", executionTask=None)
        self.child = dict(id=uid(), run=uid(), projectID=self.plan["projectID"],
                          taskMode="agent", sourcePlan=self.plan["id"])
        self.child["thread"] = self.child["id"]
        self.rows = {row["id"]: row for row in (self.plan, self.child)}
        self.writes = []
        self.drop = False

    def request(self, **kw):
        self.assertEqual(kw["action"], "compose")
        if kw["mode"] == "read":
            return self.rows[kw["task"]].copy()
        self.assertEqual(set(kw), {"action", "mode", "task", "run", "projectID", "planRevision", "operationID", "confirmed"})
        self.assertEqual(kw["mode"], "executePlan")
        self.assertIs(kw["confirmed"], True)
        self.writes.append(uid(kw["operationID"]))
        if not self.drop:
            self.plan.update(executionTask=self.child["id"], canExecutePlan=False, planRevision="updated")
        raise OSError("lost reply")

    def test_card_identity(self):
        key = presentation_key(self.plan)
        self.assertIsNotNone(key)
        self.assertEqual(key, presentation_key(dict(self.plan, answer="updated")))
        for field in ("id", "run", "projectID", "planRevision"):
            self.assertNotEqual(key, presentation_key(dict(self.plan, **{field: uid()})))
        for change in (dict(archived=True), dict(executionTask=uid()), dict(modelChanged=True),
                       dict(canExecutePlan=False), dict(status="running")):
            self.assertIsNone(presentation_key(dict(self.plan, **change)))
        self.assertIsNone(presentation_key(self.child))
        self.assertFalse(self.writes)

    def test_receipt_and_back(self):
        original = self.plan.copy()
        self.assertEqual(resolve(self.request, original), self.child["id"])
        self.assertEqual(resolve(self.request, original), self.child["id"])
        self.assertEqual(resolve(self.request, self.child), self.plan["id"])
        later = dict(self.child, id=uid(), run=uid())
        self.rows[later["id"]] = later
        self.assertEqual(resolve(self.request, later), self.plan["id"])
        self.assertEqual(len(self.writes), 1)

    def test_manual_retry(self):
        self.drop = True
        with self.assertRaises(Reject):
            resolve(self.request, self.plan.copy())
        self.assertEqual(len(self.writes), 1)
        self.drop = False
        self.assertEqual(resolve(self.request, self.plan.copy()), self.child["id"])
        self.assertEqual(self.writes, self.writes[:1] * 2)

    def test_stale_or_ineligible(self):
        for change in (dict(planRevision="other"), dict(run=uid()), dict(projectID=None), dict(plan="other")):
            with self.assertRaises(Reject):
                resolve(self.request, dict(self.plan, **change))
        for change in (dict(taskMode="chat"), dict(canExecutePlan=False), dict(archived=True),
                       dict(planRevision=None), dict(status="running"), dict(modelChanged=True)):
            self.assertIsNone(action(dict(self.plan, **change)))
        self.assertFalse(self.writes)

    def test_broken_links(self):
        self.plan.update(executionTask=self.child["id"])
        self.child["sourcePlan"] = uid()
        with self.assertRaises(Reject):
            resolve(self.request, self.plan.copy())
        self.child.update(sourcePlan=self.plan["id"], projectID=None)
        with self.assertRaises(Reject):
            resolve(self.request, self.plan.copy())
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
