#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Replay UI events with fixed responses. All arithmetic is tested in Swift."""

from concurrent.futures import Future
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

for name in ("Desktop", "Device", "Tools"):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / name))
from toolbox_calculator import Calculator, CalculatorChannel, toggle_sign


class Client(unittest.TestCase):
    def setUp(self):
        self.c = c = Calculator.__new__(Calculator)
        c.tool = Mock(index=0)
        c.pages = [Mock(), Mock()]
        c.ui = Mock()
        c.ui.tr = lambda en, cn: en
        c.ui.button.side_effect = lambda title, fn, *args, **kw: Mock(invoke=fn)
        c.ui.box.side_effect = lambda *args, **kw: Mock()
        c.ui.glib.timeout_add.return_value = 51
        c.pipe = Mock()
        c.worker = Mock()
        c.worker.submit.side_effect = lambda *args: Future()
        c.locale = "zh_CN"
        c.pending = c.latest = c.delay = c.carry = None
        c.closed = c.composing = c.changing = False
        c.history = []
        for attr in ("expression mode answer use rows clear number precision source target category "
                     "conversion equation swap retry").split():
            setattr(c, attr, Mock())
        c.mode.get_selected.return_value = 0
        c.expression.get_text.return_value = "sin(90)"

    def reply(self, response):
        c = self.c
        future = c.pending
        if isinstance(response, Exception):
            future.set_exception(response)
        else:
            future.set_result(response)
        callback, *args = c.ui.glib.idle_add.call_args.args
        self.assertFalse(callback(*args))

    def action(self):
        method, action = self.c.worker.submit.call_args.args
        self.assertIs(method, self.c.pipe.request)
        return action

    def test_previous_angle_not_reapplied(self):
        c = self.c
        c.evaluate()
        self.assertEqual(self.action(), dict(op="evaluate", expression="sin(90)", angleMode="degrees", locale="zh_CN"))
        self.reply(dict(expression="sin(90)", result="1", input="1"))
        row, = c.history
        reuse = row.append.call_args_list[0].args[0].invoke
        c.mode.get_selected.return_value = 1
        c.invalidate()
        self.assertIsNone(c.carry)
        reuse()
        self.assertEqual(self.action()["angleMode"], "radians")
        c.mode.set_selected.assert_not_called()
        self.reply(dict(expression="sin(90)", result="0.8939966636", input="0.8939966636005579"))
        self.assertEqual(len(c.history), 2)
        c.clear_history()
        reuse()
        self.assertFalse(c.history)
        self.assertEqual(c.worker.submit.call_count, 2)

    def test_display_and_full_carry(self):
        c = self.c
        c.expression.get_text.return_value = "1/3"
        c.evaluate()
        self.reply(dict(expression="1/3", result="0.3333333333", input="0.3333333333333333"))
        c.answer.update.assert_called_with("0.3333333333", "0.3333333333")
        c.transfer()
        c.number.set_text.assert_called_once_with("0.3333333333333333")
        c.tool.selector.set_selected.assert_called_once_with(1)
        c.invalidate()
        c.transfer()
        self.assertEqual(c.number.set_text.call_count, 1)

    def test_late_reply_does_not_return_on_same_text(self):
        c = self.c
        c.evaluate()
        c.invalidate()
        c.evaluate()
        self.assertEqual(c.worker.submit.call_count, 1)
        self.reply(dict(expression="sin(90)", result="1", input="1"))
        self.assertIsNone(c.carry)
        self.assertFalse(c.history)
        self.assertEqual(c.worker.submit.call_count, 2)
        c.unmap(c.pages[0])
        self.reply(dict(expression="sin(90)", result="1", input="1"))
        self.assertFalse(c.history)
        self.assertIsNone(c.carry)

    def test_error_no_carry_or_replay(self):
        c = self.c
        for error in ({"error": "divisionByZero"}, EOFError()):
            c.evaluate()
            self.reply(error)
            self.assertFalse(c.history)
            self.assertIsNone(c.carry)
            c.answer.update.assert_called_with()
        self.assertEqual(c.worker.submit.call_count, 2)
        c.answer.message.assert_called_with("Could not finish. Try again.")

    def test_latest_only_with_unit_ids(self):
        c = self.c
        c.tool.index = 1
        c.units = [{"category":"time", "units":[{"id":"millisecond", "symbol":"ms"}, {"id":"s", "symbol":"s"}]}]
        c.category.get_selected.return_value = c.source.get_selected.return_value = 0
        c.target.get_selected.return_value = 1
        c.target.get_selected_item.return_value.get_string.return_value = "s"
        for val, digits in (("1", 2), ("12", 0), ("123", 6)):
            c.number.get_text.return_value = val
            c.precision.get_value_as_int.return_value = digits
            c.changed()
            c.dispatch()
        self.assertEqual(c.worker.submit.call_count, 1)
        self.reply(dict(result="0.001", equation="1 ms = 0.001 s"))
        self.assertEqual(c.worker.submit.call_count, 2)
        c.conversion.update.assert_called_with()
        self.assertEqual(self.action(), dict(op="convert", category="time", source="millisecond", target="s",
                                             precision=6, input="123", locale="zh_CN"))
        self.reply(dict(result="0.123", equation="123 ms = 0.123 s"))
        c.conversion.update.assert_called_with("0.123", "0.123 s")
        c.equation.set_text.assert_called_with("123 ms = 0.123 s")

    def test_pending_close(self):
        c = self.c
        c.evaluate()
        c.shutdown()
        self.reply(dict(expression="sin(90)", result="1", input="1"))
        c.worker.submit.assert_called_with(c.pipe.close)
        self.assertFalse(c.history)

    def test_local_limits_and_composition(self):
        c = self.c
        c.composing = True
        c.evaluate()
        c.insert("C")
        c.expression.set_text.assert_not_called()
        c.composing = False
        c.expression.get_text.return_value = "π" * 513
        c.evaluate()
        c.worker.submit.assert_not_called()
        c.answer.message.assert_called_once()

    def test_pad_selection_and_sign(self):
        c = self.c
        c.expression.get_selection_bounds.return_value = (True, 1, 3)
        c.insert("x²")
        c.expression.insert_text.assert_called_once_with("^2", 1)
        c.expression.get_selection_bounds.return_value = ()
        c.expression.get_position.return_value = 3
        c.insert("⌫")
        c.expression.delete_text.assert_called_once_with(2, 3)
        for expr, expected in [("12", "-12"), ("2+3", "2+-3"), ("2-3", "2--3"), ("1e-3", "-1e-3")]:
            self.assertEqual(toggle_sign(expr), expected)
            self.assertEqual(toggle_sign(expected), expr)

    def test_handshake_first(self):
        channel = CalculatorChannel(".", (1, 1))
        channel.open = Mock(side_effect=EOFError)
        channel.exchange = Mock()
        with self.assertRaises(EOFError):
            channel.request(dict(op="evaluate", expression="1", angleMode="degrees", locale="en_US"))
        channel.exchange.assert_not_called()


if __name__ == "__main__":
    unittest.main()
