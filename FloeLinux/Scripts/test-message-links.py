#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Message links are read only on explicit visits, including earlier turns."""

from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-task-browser.py")))
import message_links as links
import task_browser
from store import uid

LINK = "https://reading.example.org/a_(b)"


class Locations(unittest.TestCase):
    def test_boundaries(self):
        raw = f"📖 阅读（{LINK}），[next]({LINK})."
        self.assertEqual([raw[a:b] for a, b, _ in links.links(raw)], [LINK, LINK])
        self.assertEqual(len(links.links((LINK + " ") * 100)), 32)
        self.assertFalse(links.links(LINK + "a" * 5000))

    def test_rejected(self):
        for raw in (
            "http://example.org",
            "https://127.0.0.1",
            "https://user@example.org",
            LINK + "?token=invalid",
            "file:///fake",
            "prefix" + LINK,
        ):
            self.assertFalse(links.links(raw), raw)

    def test_literals(self):
        self.assertEqual(task_browser.matches("中A+中a+", "a+"), [(1, 3), (4, 6)])
        self.assertEqual(task_browser.matches("中ß中", "中"), [(0, 1), (2, 3)])
        self.assertFalse(task_browser.matches("foo", ""))
        self.assertFalse(task_browser.matches("a" * 300, "a" * 257))


class Visits(unittest.TestCase):
    base_case = base["Draft"]
    fixture = base_case.fixture
    native = fixture.native
    prepare = fixture.prepare
    row = fixture.row
    mutate = fixture.mutate
    context = fixture.context

    def setUp(self):
        self.base_case.setUp(self)
        self.w = Mock(
            closed=False,
            page="task",
            temp=None,
            task=self.key,
            project=None,
            root=self.root,
            state={"online": True},
            snapshot=dict(self.info),
            generation=7,
        )
        self.label = Mock()
        self.label.get_root.return_value = self.w.win
        self.label.get_text.return_value = LINK
        self.i = self.w.inspector
        self.i.menu = None
        self.i.bound = self.owner
        self.i.browser.service = self.service
        self.mutate(self.key, output=LINK)

    def request(self, cid=None):
        links.follow(self.w, Mock(), self.label, cid, "answer", LINK, links.links(LINK)[0])
        work, finish = self.w.async_call.call_args.args
        result = work()
        self.i.browser.start.assert_not_called()
        return lambda: finish(result)

    def test_open_once(self):
        finish = self.request()
        finish()
        finish()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_previous_turn_and_clipped_url(self):
        self.mutate(self.key, output=LINK + "/more")
        self.request()()
        self.i.browser.start.assert_not_called()
        self.mutate(self.owner[3], output=LINK)
        self.request(self.owner[3])()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_switch(self):
        finish = self.request()
        self.w.generation += 1
        finish()
        self.i.browser.start.assert_not_called()

    def test_changed_run(self):
        finish = self.request()
        self.w.snapshot["run"] = uid()
        finish()
        self.i.browser.start.assert_not_called()

    def test_superseded(self):
        old = self.request()
        new = self.request()
        old()
        self.i.browser.start.assert_not_called()
        new()
        self.i.browser.start.assert_called_once_with(LINK)

    def test_revoked(self):
        self.fixture.move_to_project(self)
        self.w.project = self.w.snapshot["projectID"] = self.grant
        self.i.bound = self.owner
        finish = self.request()
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        finish()
        self.i.browser.start.assert_not_called()


if __name__ == "__main__":
    unittest.main()
