# SPDX-License-Identifier: MPL-2.0
"""GTK calculator and converter. Numerical operations and formatting belong to Swift."""

from concurrent.futures import ThreadPoolExecutor
import re

from store import check, verify_root
from toolbox_panel import Output, accessible, dropdown, entry
from toolbox_timer import Channel


CATEGORIES = {
    "length": ("Length", "长度"), "area": ("Area", "面积"), "volume": ("Volume", "体积"),
    "temperature": ("Temperature", "温度"), "pressure": ("Pressure", "压力"), "mass": ("Mass", "质量"),
    "speed": ("Speed", "速度"), "time": ("Time", "时间"), "dataSize": ("Data size", "数据容量"),
}
ERRORS = {
    "invalid": ("Check the input.", "请检查输入。"),
    "empty": ("Enter an expression.", "请输入算式。"),
    "syntax": ("Check the expression.", "请检查算式。"),
    "divisionByZero": ("Cannot divide by zero.", "不能除以 0。"),
    "domain": ("Outside the function domain.", "超出函数定义域。"),
    "range": ("Number out of range.", "数值超出范围。"),
    "limit": ("Input or result exceeds the limit.", "输入或结果超出限制。"),
    "number": ("Enter a number.", "请输入数值。"),
    "units": ("Incompatible units.", "单位类别不一致。"),
    "absoluteZero": ("Below absolute zero.", "低于绝对零度。"),
}


class CalculatorChannel(Channel):
    argument = "--calculator"
    greeting = {"v": 1, "op": "calculator", "event": "ready"}
    request_limit = 8193
    reply_limit = 65536

    def request(self, action):
        try:
            if self.identity is None:
                self.identity = verify_root(self.root, True)
            if not self.proc:
                self.open()
            reply = self.exchange(action)
            if "error" in reply:
                check(len(reply) == 1 and reply["error"] in ERRORS)
            elif action["op"] == "units":
                groups = reply["groups"]
                check(len(groups) == len(CATEGORIES) and {g["category"] for g in groups} == CATEGORIES.keys())
                for group in groups:
                    units = group["units"]
                    check(2 <= len(units) <= 64 and len({u["id"] for u in units}) == len(units))
                    for unit in units:
                        check(all(isinstance(unit[k], str) and unit[k].isprintable()
                                  and 0 < len(unit[k]) <= 32 for k in ("id", "symbol")))
            else:
                fields = ("expression", "result", "input") if action["op"] == "evaluate" else ("result", "equation")
                check(set(reply) == set(fields))
                check(all(isinstance(v, str) and 0 < len(v.encode()) <= 1024 for v in reply.values()))
            return reply
        except Exception:
            self.close()
            raise


def toggle_sign(text):
    """Edit the final number, keeping the exponent and any preceding binary operator intact."""
    number = re.search(r"(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$", text)
    if not number:
        return text
    head = text[:number.start()]
    if head.endswith(("-", "−")) and (not head[:-1].strip() or head[:-1].rstrip()[-1] in "(+-−*/×÷^"):
        return head[:-1] + number.group()
    return head + "-" + number.group()


class Calculator:
    def __init__(self, tool):
        self.tool, self.ui = tool, tool.ui
        self.pages = tool.panels[:2]
        self.pipe = CalculatorChannel(tool.window.root, None)
        self.worker = ThreadPoolExecutor(max_workers=1)
        self.pending = self.latest = self.delay = None
        self.closed = self.composing = self.changing = False
        self.units = self.carry = self.wide = None
        self.history = []
        self.locale = self.ui.tr("en_US", "zh_CN")
        self.build_pad(self.pages[0])
        self.build_converter(self.pages[1])
        self.pages[1].connect("map", self.enter)
        for page in self.pages:
            page.connect("unmap", self.unmap)
        tool.dialog.connect("unrealize", self.shutdown)

    def build_pad(self, page):
        ui, tr, gtk = self.ui, self.ui.tr, self.ui.gtk
        self.columns = ui.box(True, 14)
        page.append(self.columns)
        left = ui.box(True, 8, hexpand=True)
        self.columns.append(left)
        top = ui.box(spacing=6)
        self.expression = entry(ui, tr("Expression", "算式"))
        self.mode = dropdown(ui, tr("Angle", "角度"), ["DEG", "RAD"])
        top.append(self.expression)
        top.append(self.mode)
        left.append(top)
        self.answer = Output(ui, left)
        self.answer.status.add_css_class("calc-result")
        self.use = ui.button(tr("Use in converter", "带入换算"), self.transfer, "go-next", only=True)
        self.answer.row.append(self.use)
        self.use.set_sensitive(False)
        self.expression.connect("activate", self.evaluate)
        self.expression.connect("changed", self.invalidate)
        self.mode.connect("notify::selected", self.invalidate)
        editor = self.expression.get_delegate()
        if isinstance(editor, gtk.Text):
            editor.connect("preedit-changed", lambda _, text: setattr(self, "composing", bool(text)))
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        page.add_controller(keys)
        grid = gtk.Grid(column_homogeneous=True, row_homogeneous=True, column_spacing=5, row_spacing=5)
        labels = {"⌫": tr("Delete", "退格"), "±": tr("Change sign", "正负号"),
                  "x²": tr("Square", "平方"), "√": tr("Square root", "平方根"), "C": tr("Clear", "清空")}
        for y, row in enumerate(("C ⌫ ( ) ^", "sin cos tan √ π", "ln log x² e ±",
                                 "7 8 9 ÷ ×", "4 5 6 + −", "1 2 3 0 .")):
            for x, token in enumerate(row.split()):
                button = ui.button(token, lambda k=token: self.insert(k), style="calc-key")
                accessible(ui, button, labels.get(token, token))
                button.get_child().get_first_child().set_xalign(0.5)
                grid.attach(button, x, y, 1, 1)
        left.append(grid)
        run = ui.button(tr("Calculate", "计算"), self.evaluate, style="primary")
        run.get_child().get_first_child().set_xalign(0.5)
        run.set_tooltip_text(tr("Calculate (Ctrl+Enter)", "计算（Ctrl+回车）"))
        left.append(run)
        right = ui.box(True, 6)
        self.columns.append(right)
        bar = ui.box(spacing=6)
        bar.append(ui.label(tr("History", "历史记录"), hexpand=True))
        self.clear = ui.button(tr("Clear history", "清空历史记录"), self.clear_history, "edit-clear", only=True)
        self.clear.set_sensitive(False)
        bar.append(self.clear)
        right.append(bar)
        self.rows = ui.box(True, 4)
        right.append(self.rows)

    def layout(self):
        if self.closed or self.tool.index != 0:
            return
        wide = self.pages[0].get_width() >= 720
        if wide != self.wide:
            self.wide = wide
            direction = self.ui.gtk.Orientation
            self.columns.set_orientation(direction.HORIZONTAL if wide else direction.VERTICAL)
            self.columns.get_last_child().set_size_request(260 if wide else -1, -1)

    def key(self, _controller, key, _code, mods):
        gdk = self.ui.gdk
        if (key in (gdk.KEY_Return, gdk.KEY_KP_Enter) and not self.composing
                and mods & self.ui.gtk.accelerator_get_default_mod_mask() == gdk.ModifierType.CONTROL_MASK):
            self.evaluate()
            return True
        return False

    def insert(self, key):
        if self.composing:
            return
        expr = self.expression
        span = expr.get_selection_bounds()
        lo, hi = span[-2:] if span and (len(span) == 2 or span[0]) else (expr.get_position(),) * 2
        if key == "C":
            expr.set_text("")
        elif key == "±":
            expr.set_text(toggle_sign(expr.get_text()))
            expr.set_position(-1)
        elif key == "⌫":
            if lo != hi:
                expr.delete_selection()
            elif expr.get_position() > 0:
                expr.delete_text(expr.get_position() - 1, expr.get_position())
        else:
            token = {"π": "pi", "√": "sqrt(", "x²": "^2"}.get(key, key)
            if key in ("sin", "cos", "tan", "ln", "log"):
                token += "("
            text = expr.get_text()
            if len((text[:lo] + token + text[hi:]).encode()) <= 1024:
                expr.delete_selection()
                expr.set_position(expr.insert_text(token, lo))
        expr.grab_focus_without_selecting()

    def invalidate(self, *_):
        self.leave()
        self.answer.update()
        self.use.set_sensitive(False)
        self.carry = None

    def evaluate(self, *_):
        if self.composing or not self.active(0):
            return
        self.invalidate()
        source = self.expression.get_text()
        if len(source.encode()) > 1024:
            self.answer.message(self.ui.tr(*ERRORS["limit"]))
            return
        if not source.strip():
            self.answer.message(self.ui.tr(*ERRORS["empty"]))
            return
        self.request(0, dict(op="evaluate", angleMode=("degrees", "radians")[self.mode.get_selected()],
                             expression=source, locale=self.locale))

    def evaluated(self, reply):
        source, result = reply["expression"], reply["result"]
        self.carry = reply["input"]
        self.answer.update(result, result)
        self.use.set_sensitive(True)

        def restore():
            if self.active(0) and row in self.history and not self.composing:
                self.expression.set_text(source)
                self.expression.set_position(-1)
                self.evaluate()

        ui = self.ui
        row = ui.box(spacing=4)
        reuse = ui.button(source + " = " + result, restore)
        reuse.set_hexpand(True)
        row.append(reuse)
        row.append(ui.button(ui.tr("Copy result", "复制结果"), lambda: row.get_clipboard().set(result),
                             "edit-copy", only=True))
        self.rows.prepend(row)
        self.history.append(row)
        if len(self.history) > 12:
            self.rows.remove(self.history.pop(0))
        self.clear.set_sensitive(True)

    def clear_history(self):
        self.ui.clear(self.rows)
        self.history.clear()
        self.clear.set_sensitive(False)

    def transfer(self):
        if self.active(0) and self.carry is not None and not self.composing:
            self.number.set_text(self.carry)
            self.tool.selector.set_selected(1)
            self.number.grab_focus_without_selecting()
            self.number.set_position(-1)

    def build_converter(self, page):
        ui, tr, gtk = self.ui, self.ui.tr, self.ui.gtk
        self.category = dropdown(ui, tr("Category", "类别"), [])
        page.append(self.category)
        units = ui.box(spacing=8)
        self.source = dropdown(ui, tr("From", "原单位"), [])
        self.target = dropdown(ui, tr("To", "目标单位"), [])
        self.swap = ui.button(tr("Swap units", "交换单位"), self.swap_units, "object-flip-horizontal", only=True)
        for control in (self.source, self.target):
            control.set_hexpand(True)
        for control in (self.source, self.swap, self.target):
            units.append(control)
        page.append(units)
        row = ui.box(spacing=8)
        self.number = self.tool.number = entry(ui, tr("Value", "数值"))
        self.number.set_text("1")
        row.append(self.number)
        decimals = tr("Decimals", "小数位")
        row.append(ui.label(decimals))
        self.precision = accessible(ui, gtk.SpinButton.new_with_range(0, 6, 1), decimals)
        self.precision.set_value(2)
        row.append(self.precision)
        page.append(row)
        self.conversion = Output(ui, page)
        self.conversion.status.add_css_class("calc-result")
        self.equation = ui.label("", "small", True)
        page.append(self.equation)
        self.retry = ui.button(tr("Reload units", "重新加载单位"), self.enter)
        self.retry.set_visible(False)
        page.append(self.retry)
        self.category.connect("notify::selected", self.change_category)
        for control in (self.source, self.target):
            control.connect("notify::selected", self.changed)
        self.precision.connect("value-changed", self.changed)
        self.number.connect("changed", self.changed)
        self.swap.set_sensitive(False)

    def enter(self, *_):
        if not self.active(1):
            return
        self.retry.set_visible(False)
        if self.units is None:
            self.request(1, dict(op="units"))
        else:
            self.changed()

    def set_groups(self, groups):
        self.changing = True
        self.units = groups
        names = [self.ui.tr(*CATEGORIES[g["category"]]) for g in groups]
        self.category.set_model(self.ui.gtk.StringList.new(names))
        self.category.set_selected(0)
        self.changing = False
        self.swap.set_sensitive(True)
        self.change_category()

    def change_category(self, *_):
        if self.changing or not self.units or self.category.get_selected() >= len(self.units):
            return
        self.changing = True
        units = self.units[self.category.get_selected()]["units"]
        model = self.ui.gtk.StringList.new([u["symbol"] for u in units])
        for i, control in enumerate((self.source, self.target)):
            control.set_model(model)
            control.set_selected(i)
        self.changing = False
        self.changed()

    def swap_units(self):
        if self.units and self.active(1):
            self.changing = True
            a, b = self.source.get_selected(), self.target.get_selected()
            self.source.set_selected(b)
            self.target.set_selected(a)
            self.changing = False
            self.changed()

    def changed(self, *_):
        if self.changing:
            return
        self.conversion.update()
        self.equation.set_text("")
        if not self.units or not self.active(1):
            return
        self.leave()
        value = self.number.get_text()
        if not value.strip():
            return
        if len(value.encode()) > 128:
            self.conversion.message(self.ui.tr(*ERRORS["limit"]))
            return
        group = self.units[self.category.get_selected()]
        units = group["units"]
        self.request(1, dict(op="convert", category=group["category"], input=value, locale=self.locale,
                             source=units[self.source.get_selected()]["id"],
                             target=units[self.target.get_selected()]["id"],
                             precision=self.precision.get_value_as_int()), debounce=True)

    def active(self, index):
        return not self.closed and self.tool.index == index and self.pages[index].get_mapped()

    def unmap(self, page):
        if self.latest and self.pages[self.latest[0]] is page:
            self.leave()

    def leave(self):
        self.latest = None
        if self.delay:
            self.ui.glib.source_remove(self.delay)
            self.delay = None

    def request(self, index, action, *, debounce=False):
        self.leave()
        self.latest = (index, action)
        if debounce:
            self.delay = self.ui.glib.timeout_add(100, self.dispatch)
        else:
            self.dispatch()

    def dispatch(self):
        self.delay = None
        if not self.pending and self.latest and self.active(self.latest[0]):
            current = self.latest
            self.pending = self.worker.submit(self.pipe.request, current[1])
            self.pending.add_done_callback(lambda f: self.ui.glib.idle_add(self.finish, f, current))
        return False

    def finish(self, future, current):
        if future is not self.pending or self.closed:
            return False
        self.pending = None
        if current is not self.latest:
            if self.latest and not self.delay:
                self.dispatch()
            return False
        self.latest = None
        index, action = current
        if not self.active(index):
            return False
        output = self.conversion if index else self.answer
        if future.exception():
            output.message(self.ui.tr("Could not finish. Try again.", "未能完成，请重试。"))
            self.retry.set_visible(action["op"] == "units")
            return False
        reply = future.result()
        if "error" in reply:
            output.message(self.ui.tr(*ERRORS[reply["error"]]))
            self.retry.set_visible(action["op"] == "units")
        elif action["op"] == "units":
            self.set_groups(reply["groups"])
        elif action["op"] == "evaluate":
            self.evaluated(reply)
        else:
            result = reply["result"]
            self.conversion.update(result, result + " " + self.target.get_selected_item().get_string())
            self.equation.set_text(reply["equation"])
        return False

    def shutdown(self, *_):
        if not self.closed:
            self.closed = True
            self.leave()
            self.worker.submit(self.pipe.close)
            self.worker.shutdown(wait=False)
