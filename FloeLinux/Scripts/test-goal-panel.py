#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local-only goal requests must not serialize the task editor."""
from pathlib import Path
import sys
import unittest

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
from goal_panel import definition, request


class Panel(unittest.TestCase):
    def setUp(self):
        self.form = dict(objective="Verify", criteria=["first", "second"])
        self.detail = dict(id="task", projectID="project", run="run", files=["secret"], text="draft",
                           goal=dict(actions=["confirm", "edit", "continue"], revision="one", **self.form))

    def test_form(self):
        self.assertEqual(definition(" Verify ", "first\nsecond "), self.form)
        for bad in ("", "a\na", "文" * 342, "\n".join(map(str, range(9)))):
            self.assertIsNone(definition("check", bad))
        self.assertIsNone(definition("文" * 2731, "ok"))

    def test_start_binding(self):
        def build(project=None, draft="D"):
            return request(project, None, "start", dict(self.form, files=["secret"], text="draft"), "M", draft)
        first = build()
        self.assertIsNone(first["projectID"])
        self.assertEqual(first, build())
        self.assertEqual(set(first), {"projectID", "action", "mode", "operationID", "objective", "criteria",
                                     "confirmed", "modelBinding"})
        self.assertNotEqual(first["operationID"], build("grant")["operationID"])
        self.assertNotEqual(first["operationID"], build(draft="other")["operationID"])

    def test_scope_and_review(self):
        def build(change, checked=None, project="project"):
            return request(project, self.detail, change, dict(self.form, checked=checked), "M", "D")
        with self.assertRaises(ValueError):
            build("stop")
        with self.assertRaises(ValueError):
            build("continue", project=None)
        for checked in ([True, False], [True], [], [1, 1]):
            with self.assertRaises(ValueError):
                build("confirm", checked)
        self.assertTrue(build("confirm", [True, True])["confirmed"])
        first = build("continue")
        self.assertTrue(first["confirmed"])
        self.assertEqual(set(first), {"projectID", "task", "run", "action", "mode", "operationID",
                                     "goalRevision", "confirmed", "change"})
        self.detail["goal"]["revision"] = "two"
        self.assertNotEqual(first["operationID"], build("continue")["operationID"])


if __name__ == "__main__":
    unittest.main()
