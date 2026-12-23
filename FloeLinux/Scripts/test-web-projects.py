#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Only the local project owner may change the web permission."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
from web_projects import change, display_name


class Changes(unittest.TestCase):
    def setUp(self):
        self.row = dict(id="grant", name="Lab", revision="", files=True, shared=False, webFiles=False)

    def test_web_name(self):
        self.assertEqual(display_name(self.row, "Lab · Alpha"), "Lab · Alpha")
        self.row.update(webName="2 · Lab")
        self.assertEqual(display_name(self.row, "Lab · Alpha"), "2 · Lab · Alpha")
        self.assertEqual(display_name(self.row, "Lab"), "2 · Lab")

    def test_share_text_only(self):
        self.assertEqual(change(self.row, "shared", True), dict(action="web-scope", mode="set",
                         projectID="grant", revision="", shared=True, files=False))

    def test_dependent_files(self):
        with self.assertRaises(ValueError):
            change(self.row, "webFiles", True)
        self.row.update(shared=True, files=False)
        with self.assertRaises(ValueError):
            change(self.row, "webFiles", True)
        self.row.update(files=True, revision="prior")
        self.assertEqual(change(self.row, "webFiles", True), dict(action="web-scope", mode="set",
                         projectID="grant", revision="prior", shared=True, files=True))

    def test_revoke_both(self):
        self.row.update(shared=True, webFiles=True, revision="old")
        self.assertEqual(change(self.row, "shared", False), dict(action="web-scope", mode="set",
                         projectID="grant", revision="old", shared=False, files=False))
        with self.assertRaises(ValueError):
            change(self.row, "shared", "false")


if __name__ == "__main__":
    unittest.main()
