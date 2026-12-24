#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Check message menus without touching a real clipboard or display."""

from pathlib import Path
import runpy
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import message_menu as menu
from store import Reject, uid

SAMPLE = "说明\n  ````python\r\n    f('`x`')\r\n```\r\n\r\n  `````\r\n~~~js\n\t中文+\n~~~"


class Fences(unittest.TestCase):
    def test_offsets(self):
        self.assertEqual(
            [(SAMPLE[a:b], lang) for a, b, lang in menu.code_blocks(SAMPLE)],
            [("    f('`x`')\r\n```\r\n\r\n", "python"), ("\t中文+\n", "js")],
        )

    def test_invalid(self):
        for raw in (
            "",
            "inline ```x```",
            "```\na",
            "```\na\n~~~",
            "```\na\n    ```",
            "```\n \n\t\n```",
            "\t```\nx\n```",
            "```bad`\nx\n```",
            "```\na\n``` trailing",
        ):
            self.assertEqual(menu.code_blocks(raw), [], raw)

    def test_unfinished_and_empty_skipped(self):
        text = "~~~\n~~~\n```c++\n\nint a;\n```\n```\nx"
        self.assertEqual([(text[a:b], lang) for a, b, lang in menu.code_blocks(text)], [("\nint a;\n", "c++")])


class Clipboard(unittest.TestCase):
    call = base["Modes"].call
    start = base["Modes"].start

    def setUp(self):
        base["Modes"].setUp(self)
        self.row = self.start("chat", SAMPLE)
        self.clip = Mock()
        self.queue = []
        self.w = SimpleNamespace(
            snapshot=self.row,
            page="task",
            task=self.row["id"],
            project=self.grant,
            root=self.store.root,
            win=SimpleNamespace(get_clipboard=lambda: self.clip),
            closed=False,
            busy=False,
            generation=1,
            edit=None,
            contents=lambda: "draft",
            banner=Mock(),
            async_call=lambda work, finish: self.queue.append((work, finish)),
        )
        self.label = Mock()
        self.label.get_text.return_value = self.row["prompt"]
        self.label.get_root.return_value = self.w.win

    def select(self, cid=None, field="prompt"):
        with patch.object(menu, "message", side_effect=lambda ui, label, name, actions, recovery=None: actions(None)):
            run, _, _, blocks = menu.regular(
                self.w, SimpleNamespace(tr=lambda en, zh: en), self.label, field, cid
            )
            self.assertTrue(blocks)
            return run

    def finish(self):
        work, finish = self.queue.pop()
        try:
            value = work()
        except Reject:
            value = None
        finish(value)

    def test_second_and_first(self):
        with patch.object(menu.local_reading, "read_attachment", side_effect=AssertionError):
            for n, value in ((1, "\t中文+\n"), (0, "    f('`x`')\r\n```\r\n\r\n")):
                self.select()(False, n)
                self.clip.set.assert_not_called()
                self.finish()
                self.clip.set.assert_called_once_with(value)
                self.clip.reset_mock()

    def test_answer_and_old_turn(self):
        self.engine.write_text(self.engine.read_text().replace('text=mode+" reply"', "text=" + repr(SAMPLE)))
        self.assertTrue(self.worker.next_task())
        self.select(field="answer")(False, 1)
        self.finish()
        self.clip.set.assert_called_once_with("\t中文+\n")
        self.clip.reset_mock()
        nxt = self.call("follow", task=self.row["id"], run=self.row["run"], text="next", operationID=uid())
        self.w.task = nxt["id"]
        self.w.snapshot = nxt
        self.select(self.row["id"], "answer")(False, 0)
        self.finish()
        self.clip.set.assert_called_once_with("    f('`x`')\r\n```\r\n\r\n")

    def test_stale_and_hidden(self):
        self.select()(False, 1)
        self.w.generation += 1
        self.finish()
        self.select()(False, 0)
        self.label.get_mapped.return_value = False
        self.finish()
        self.label.get_mapped.return_value = True
        old = self.select()
        self.w.page = "center"
        old(False, 0)
        self.assertFalse(self.queue)
        self.clip.set.assert_not_called()

    def test_changed_and_invalid_index(self):
        run = self.select()
        run(True, 0)
        run(False, -1)
        run(False, 2)
        self.assertFalse(self.queue)
        run(False, 1)
        self.label.get_text.return_value = "edited"
        self.finish()
        self.clip.set.assert_not_called()

    def test_partial_closing_line(self):
        self.label.get_text.return_value = SAMPLE.split("`\r\n~~~")[0]
        self.select()(False, 0)
        self.finish()
        self.clip.set.assert_not_called()

    def test_truncation_of_a_real_old_turn(self):
        self.assertTrue(self.worker.next_task())
        nxt = self.call("follow", task=self.row["id"], run=self.row["run"], text="next", operationID=uid())
        self.w.task, self.w.snapshot = nxt["id"], nxt
        self.label.get_text.return_value = SAMPLE.split("`\r\n~~~")[0]
        # The extra marker in the original still makes a legal close.
        self.select(self.row["id"])(False, 0)
        self.finish()
        self.clip.set.assert_called_once()
        self.clip.reset_mock()
        with patch.object(menu.local_reading, "message", return_value=self.label.get_text() + "suffix"):
            self.select(self.row["id"])(False, 0)
            self.finish()
        self.clip.set.assert_not_called()

    def test_revoked_after_click(self):
        self.select()(False, 0)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.finish()
        self.clip.set.assert_not_called()
        self.w.banner.set_text.assert_called_once()


if __name__ == "__main__":
    unittest.main()
