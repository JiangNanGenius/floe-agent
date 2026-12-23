# SPDX-License-Identifier: MPL-2.0
"""Local GTK tools. No conversation, project, permission or device transport."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Event

import floe_tools as tools

EDIT_LIMIT = 256 * 1024
PREVIEW = 16384


class Jobs:
    """One worker per open toolbox. Only the current operation may update GTK."""

    def __init__(self, timer):
        self.timer = timer
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="toolbox")
        self.pending = None
        self.closed = False

    def cancel(self):
        if self.pending:
            event, future = self.pending
            self.pending = None
            event.set()
            future.cancel()

    def close(self, *_):
        self.closed = True
        self.cancel()
        self.worker.shutdown(wait=False, cancel_futures=True)
        return False

    def run(self, work, finish, progress=None):
        if self.closed:
            return
        self.cancel()
        event = Event()
        values = [0.0]

        def advance(done, size):
            values[0] = done / max(1, size)

        future = self.worker.submit(work, event, advance)
        self.pending = (event, future)

        def poll():
            if event.is_set() or self.closed:
                return False
            if not future.done():
                if progress:
                    progress(values[0])
                return True
            self.pending = None
            try:
                value = future.result()
            except tools.Problem as exc:
                finish(None, exc)
            except Exception:
                finish(None, tools.Problem("Could not finish. Retry.", "未完成，请重试"))
            else:
                finish(value, None)
            return False

        self.timer(60, poll)


def accessible(ui, widget, name):
    widget.update_property([ui.gtk.AccessibleProperty.LABEL], [name])
    return widget


def dropdown(ui, name, items):
    return accessible(ui, ui.gtk.DropDown.new_from_strings(list(items)), name)


def entry(ui, name):
    return accessible(ui, ui.gtk.Entry(hexpand=True, placeholder_text=name), name)


def editor(ui, page, name, editable=True):
    gtk = ui.gtk
    view = accessible(
        ui, gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR, monospace=True, editable=editable), name
    )
    scroller = gtk.ScrolledWindow(vexpand=True, child=view, min_content_height=80)
    scroller.set_policy(gtk.PolicyType.NEVER, gtk.PolicyType.AUTOMATIC)
    scroller.add_css_class("compose")
    page.append(scroller)
    buf = view.get_buffer()
    buf.set_enable_undo(False)
    return buf


def contents(buf):
    return buf.get_text(*buf.get_bounds(), False)


class Output:
    def __init__(self, ui, page):
        self.ui = ui
        self.panel = page
        self.value = None
        self.status = ui.label("", "small", True, hexpand=True)
        self.copy = ui.button(ui.tr("Copy", "复制"), self.copy_result, "edit-copy", only=True)
        self.copy.set_sensitive(False)
        self.row = ui.box(spacing=5)
        self.row.append(self.status)
        self.row.append(self.copy)
        page.append(self.row)

    def copy_result(self):
        if self.value is not None:
            self.panel.get_clipboard().set(self.value)

    def message(self, text=""):
        self.status.set_text(text)
        self.status.set_visible(bool(text))

    def update(self, value=None, message=""):
        self.value = value
        self.copy.set_sensitive(value is not None)
        self.message(message)

    def error(self, exc):
        self.update(None, self.ui.tr(str(exc), exc.chinese))


class Toolbox:
    def __init__(self, window, ui, dialog=None):
        self.ui = ui
        self.window = window
        self.index = 0
        gtk, tr = ui.gtk, ui.tr
        self.jobs = Jobs(ui.glib.timeout_add)
        self.panels = []
        self.buttons = []
        self.interrupt = {}
        self.layout = ui.box()
        rail = ui.box(True, 5, width_request=166)
        rail.add_css_class("rail")
        self.layout.append(rail)
        main = ui.box(True, hexpand=True)
        self.layout.append(main)
        names = [
            tr("Calculator", "计算器"),
            tr("Unit converter", "单位换算"),
            tr("JSON formatter", "JSON 格式化"),
            tr("Encoding", "文本编码"),
            tr("File checksum", "文件校验"),
        ]
        icons = [
            "accessories-calculator",
            "object-flip-horizontal",
            "text-x-generic",
            "insert-text",
            "document-properties",
        ]
        if tools.has_qr():
            names.append(tr("QR code", "二维码"))
            icons.append("image-x-generic")
        self.selector = dropdown(ui, tr("Tool", "工具"), names)
        self.selector.set_visible(False)
        main.append(ui.margins(self.selector, 10))
        pages = gtk.Stack(vexpand=True, hhomogeneous=False, vhomogeneous=False, transition_duration=0)
        main.append(pages)
        for i, name in enumerate(names):
            page = ui.margins(ui.box(True, 10), 18)
            self.panels.append(page)
            page.append(ui.label(name, "title"))
            pages.add_named(ui.scroll(page), str(i))
            choose = ui.button(name, lambda n=i: self.selector.set_selected(n), icons[i])
            if not i:
                choose.set_margin_top(14)
            rail.append(choose)
            self.buttons.append(choose)
        self.convert(self.panels[1])
        self.calculator(self.panels[0])
        self.text(2, False)
        self.text(3, True)
        self.checksum(self.panels[4])
        if len(self.panels) > 5:
            self.qr(self.panels[5])

        def switch(*_):
            idx = self.selector.get_selected()
            if idx >= len(names):
                return
            if self.jobs.pending:
                self.jobs.cancel()
                self.interrupt[self.index]()
            self.index = idx
            pages.set_visible_child_name(str(idx))
            for n, b in enumerate(self.buttons):
                if n == idx:
                    b.add_css_class("selected")
                else:
                    b.remove_css_class("selected")

        def resize(widget, _clock):
            compact = widget.get_width() < 690
            if compact != self.selector.get_visible():
                rail.set_visible(not compact)
                self.selector.set_visible(compact)
                for page in self.panels:
                    page.get_first_child().set_visible(not compact)
            return True

        self.layout.add_tick_callback(resize)
        self.selector.connect("notify::selected", switch)
        switch()
        self.dialog = dialog or window.modal(
            tr("Toolbox", "工具箱"),
            panel=self.layout,
            width=min(830, window.win.get_width() - 28),
            height=min(620, window.win.get_height() - 24),
        )[0]
        self.dialog.connect("close-request", self.jobs.close)
        self.dialog.connect("unrealize", self.jobs.close)

    def calculator(self, page):
        ui = self.ui
        tr = ui.tr
        top = ui.box(spacing=6)
        expr = entry(ui, tr("Expression", "算式"))
        mode = dropdown(ui, tr("Angle", "角度"), [tr("Deg", "角度"), tr("Rad", "弧度")])
        top.append(expr)
        top.append(mode)
        page.append(top)
        out = Output(ui, page)
        out.status.add_css_class("calc-result")

        def use():
            if out.value is not None:
                self.number.set_text(out.value)
                self.selector.set_selected(1)
                self.number.grab_focus()

        send = ui.button(tr("Use in converter", "带入换算"), use, "go-next")
        out.row.append(send)

        def reset(*_):
            out.update()
            send.set_sensitive(False)

        reset()
        history = ui.box(True, 3)
        previous = []

        def compute(*_):
            reset()
            source = expr.get_text()
            angle = mode.get_selected()
            try:
                value = tools.calculate(source, angle == 1)
            except tools.Problem as exc:
                out.error(exc)
                return
            out.update(value, value)
            send.set_sensitive(True)

            def restore():
                mode.set_selected(angle)
                expr.set_text(source)
                expr.grab_focus_without_selecting()

            previous.append(ui.button(source + " = " + value, restore))
            history.prepend(previous[-1])
            if len(previous) > 12:
                history.remove(previous.pop(0))

        expr.connect("activate", compute)
        expr.connect("changed", reset)
        mode.connect("notify::selected", reset)

        def insert(token):
            if token == "AC":
                expr.set_text("")
            elif token == "=":
                compute()
            else:
                expr.delete_selection()
                token = token + "(" if token in tools.FUNCTIONS else token
                pos = expr.insert_text(token, expr.get_position())
                expr.set_position(pos)
            expr.grab_focus_without_selecting()

        pad = ui.gtk.Grid(column_homogeneous=True, row_homogeneous=True, column_spacing=4, row_spacing=4)
        for row, keys in enumerate(
            ("sin cos tan sqrt ^ AC", "log 7 8 9 ÷ (", "ln 4 5 6 × )", "π 1 2 3 − +", "e 0 . =")
        ):
            for col, key in enumerate(keys.split()):
                btn = ui.button(key, lambda k=key: insert(k), style="primary" if key == "=" else "calc-key")
                btn.set_has_tooltip(False)
                btn.get_child().get_first_child().set_xalign(0.5)
                pad.attach(btn, col, row, 3 if key == "=" else 1, 1)
        page.append(pad)
        page.append(history)

    def convert(self, page):
        ui = self.ui
        tr = ui.tr
        groups = list(tools.UNITS.values())
        category = dropdown(
            ui,
            tr("Category", "类别"),
            [
                tr(k.title(), z)
                for k, z in zip(
                    tools.UNITS, ["长度", "面积", "体积", "温度", "压力", "质量", "速度", "时间", "存储容量"]
                )
            ],
        )
        page.append(category)
        row = ui.box(spacing=8)
        self.number = entry(ui, tr("Value", "数值"))
        page.append(self.number)
        source = dropdown(ui, tr("From", "原单位"), groups[0])
        target = dropdown(ui, tr("To", "目标单位"), groups[0])

        def swap():
            a, b = source.get_selected(), target.get_selected()
            source.set_selected(b)
            target.set_selected(a)

        source.set_hexpand(True)
        target.set_hexpand(True)
        row.append(source)
        row.append(ui.button(tr("Swap", "互换"), swap, "object-flip-horizontal", only=True))
        row.append(target)
        page.append(row)
        out = Output(ui, page)
        out.status.add_css_class("calc-result")

        def compute(*_):
            out.update()
            text = self.number.get_text()
            a, b = source.get_selected_item(), target.get_selected_item()
            if not text or a is None or b is None:
                return
            try:
                result = tools.convert(text, a.get_string(), b.get_string())
                out.update(result, result + " " + b.get_string())
            except tools.Problem as exc:
                out.error(exc)

        def change(*_):
            i = category.get_selected()
            if i >= len(groups):
                return
            model = ui.gtk.StringList.new(list(groups[i]))
            source.set_model(model)
            target.set_model(model)
            source.set_selected(0)
            target.set_selected(1)
            compute()

        category.connect("notify::selected", change)
        for selector in (source, target):
            selector.connect("notify::selected", compute)
        self.number.connect("changed", compute)
        change()

    def text(self, index, encoding):
        ui = self.ui
        tr = ui.tr
        page = self.panels[index]
        modes = (
            ("base64-encode", "base64-decode", "url-encode", "url-decode")
            if encoding
            else ("pretty", "compact", "sort")
        )
        opts = (
            [
                tr("Base64 encode", "Base64 编码"),
                tr("Base64 decode", "Base64 解码"),
                tr("URL encode", "URL 编码"),
                tr("URL decode", "URL 解码"),
            ]
            if encoding
            else [tr("Format", "格式化"), tr("Compact", "压缩"), tr("Sort keys", "按键排序")]
        )
        action = dropdown(ui, tr("Operation", "操作"), opts)
        action.set_hexpand(True)
        src = editor(ui, page, tr("Input", "输入"))
        row = ui.box(spacing=6)
        row.append(action)
        page.append(row)
        out = Output(ui, page)
        dst = editor(ui, page, tr("Result", "结果"), False)
        original = None

        def reset(*_):
            if self.index == index:
                self.jobs.cancel()
            run.set_sensitive(True)
            cancel.set_visible(False)
            dst.set_text("")
            out.update()
            replace.set_sensitive(False)

        def stop():
            reset()
            out.message(tr("Cancelled", "已取消"))

        self.interrupt[index] = stop

        def finish(value, error):
            run.set_sensitive(True)
            cancel.set_visible(False)
            if error:
                out.error(error)
                return
            short = len(value) > PREVIEW
            out.update(value, tr("Preview · Copy for full text", "预览 · 可复制全文") if short else "")
            dst.set_text(value[:PREVIEW])
            replace.set_sensitive(not short and len(value.encode()) <= EDIT_LIMIT)

        def execute():
            reset()
            mode = action.get_selected()
            if mode >= len(modes):
                return
            text = contents(src)
            run.set_sensitive(False)
            cancel.set_visible(True)
            out.message(tr("Working…", "处理中…"))
            self.jobs.run(lambda *_: tools.transform(text, modes[mode]), finish)

        def apply():
            nonlocal original
            if out.value is None:
                return
            original = contents(src)
            src.set_text(out.value)
            undo.set_sensitive(True)

        def revert():
            nonlocal original
            if original is None:
                return
            src.set_text(original)
            original = None
            undo.set_sensitive(False)

        run = ui.button(tr("Run", "执行"), execute, style="primary")
        cancel = ui.button(tr("Cancel", "取消"), stop)
        replace = ui.button(tr("Use as input", "用作输入"), apply)
        undo = ui.button(tr("Undo", "撤销"), revert, "edit-undo", only=True)
        undo.set_sensitive(False)
        row.append(run)
        row.append(cancel)
        out.row.append(replace)
        out.row.append(undo)
        src.connect("changed", reset)
        action.connect("notify::selected", reset)
        self.bound_input(src, out, reset)
        cancel.set_visible(False)
        replace.set_sensitive(False)

    def bound_input(self, buf, out, reset):
        def before_insert(b, _where, text, length):
            if (
                length > EDIT_LIMIT
                or b.get_char_count() + len(text) > EDIT_LIMIT
                or len(contents(b).encode()) + len(text.encode()) > EDIT_LIMIT
            ):
                b.stop_emission_by_name("insert-text")
                reset()
                out.message(self.ui.tr("Input exceeds 256 KiB", "输入超过 256 KiB"))

        buf.connect("insert-text", before_insert)

    def checksum(self, page):
        ui = self.ui
        tr = ui.tr
        selected = None

        def pick():
            panel = ui.box(True, 8)
            chooser = ui.gtk.FileChooserWidget(action=ui.gtk.FileChooserAction.OPEN, vexpand=True)
            panel.append(chooser)

            def accept():
                nonlocal selected
                file = chooser.get_file()
                path = file.get_path() if file and file.is_native() else None
                reset()
                selected = Path(path) if path else None
                file_label.set_text(selected.name if selected else "")
                file_label.set_tooltip_text(path)
                if not path:
                    out.message(tr("Choose a local file", "请选择本地文件"))
                dialog.close()

            panel.append(ui.margins(ui.button(tr("Open", "打开"), accept, style="primary"), 10))
            dialog, _ = self.window.modal(
                tr("Choose file", "选择文件"), self.dialog, panel=panel, width=700, height=484
            )

        row = ui.box(spacing=8)
        row.append(ui.button(tr("Choose file", "选择文件"), pick, "document-open"))
        file_label = ui.label("", hexpand=True)
        row.append(file_label)
        page.append(row)
        name = tr("SHA-256 or checksum list (optional)", "SHA-256 或校验清单（可选）")
        page.append(ui.label(name, "small"))
        manifest = editor(ui, page, name)
        progress = ui.gtk.ProgressBar()
        page.append(progress)
        out = Output(ui, page)
        result = ui.label("", wrap=True, selectable=True)
        page.append(result)

        def reset(*_):
            if self.index == 4:
                self.jobs.cancel()
            out.update()
            result.set_text("")
            progress.set_visible(False)
            progress.set_fraction(0)
            run.set_sensitive(True)
            cancel.set_visible(False)

        def stop():
            reset()
            out.message(tr("Cancelled", "已取消"))

        self.interrupt[4] = stop

        def finish(value, error):
            reset()
            if error:
                out.error(error)
                return
            digest, match = value
            result.set_text(digest)
            out.update(
                digest,
                "SHA-256" if match is None else tr("Match", "一致") if match else tr("Mismatch", "不一致"),
            )

        def verify():
            reset()
            if not selected:
                out.message(tr("Choose a file first", "请先选择文件"))
                return
            path = selected
            raw = contents(manifest)
            run.set_sensitive(False)
            cancel.set_visible(True)
            progress.set_visible(True)
            self.jobs.run(
                lambda event, advance: tools.checksum(path, raw, event, advance),
                finish,
                progress.set_fraction,
            )

        run = ui.button(tr("Verify", "校验"), verify, style="primary")
        cancel = ui.button(tr("Cancel", "取消"), stop)
        out.row.append(run)
        out.row.append(cancel)
        cancel.set_visible(False)
        progress.set_visible(False)
        manifest.connect("changed", reset)
        self.bound_input(manifest, out, reset)

    def qr(self, page):
        ui = self.ui
        tr = ui.tr
        gtk = ui.gtk
        image = None
        src = editor(ui, page, tr("QR text", "二维码文本"))
        row = ui.box(spacing=6)
        level = dropdown(ui, tr("Error correction", "纠错"), tools.LEVELS)
        level.set_selected(1)
        scale = accessible(ui, gtk.SpinButton.new_with_range(1, 64, 1), tr("Scale", "倍率"))
        scale.set_value(8)
        for widget in (ui.label(tr("Correction", "纠错")), level, ui.label(tr("Scale", "倍率")), scale):
            row.append(widget)
        page.append(row)
        picture = gtk.Picture(can_shrink=True, height_request=186, width_request=186, halign=gtk.Align.CENTER)
        picture.set_alternative_text(tr("QR preview", "二维码预览"))
        status = ui.label("", "small", True, hexpand=True)
        footer = ui.box(spacing=6)
        footer.append(status)
        page.append(footer)
        page.append(picture)

        def reset(*_):
            nonlocal image
            if self.index == 5:
                self.jobs.cancel()
            image = None
            picture.set_paintable(None)
            status.set_text("")
            save.set_sensitive(False)
            generate.set_sensitive(True)

        self.interrupt[5] = reset

        def finish(data, error):
            nonlocal image
            reset()
            if error:
                status.set_text(tr(str(error), error.chinese))
                return
            try:
                texture = ui.gdk.Texture.new_from_bytes(ui.glib.Bytes.new(data))
            except ui.glib.Error:
                status.set_text(tr("Could not preview", "无法预览"))
                return
            picture.set_paintable(texture)
            image = data
            save.set_sensitive(True)
            status.set_text(f"{texture.get_width()} × {texture.get_height()} px")

        def start():
            reset()
            raw = contents(src)
            i = level.get_selected()
            if i >= len(tools.LEVELS):
                return
            size = scale.get_value_as_int()
            generate.set_sensitive(False)
            status.set_text(tr("Generating…", "生成中…"))
            self.jobs.run(lambda *_: tools.qr_png(raw, tools.LEVELS[i], size), finish)

        def pick():
            data = image
            if data is None:
                return
            panel = ui.box(True, 8)
            chooser = gtk.FileChooserWidget(action=gtk.FileChooserAction.SAVE, vexpand=True)
            chooser.set_current_name("QR.png")
            panel.append(chooser)
            hint = ui.label("", wrap=True)
            panel.append(hint)

            def accept():
                if image is not data or self.jobs.closed:
                    dialog.close()
                    return
                file = chooser.get_file()
                path = file.get_path() if file and file.is_native() else None
                if not path:
                    hint.set_text(tr("Choose a local file", "请选择本地文件"))
                    return
                try:
                    tools.save_png(path, data)
                except tools.Problem as exc:
                    hint.set_text(tr(str(exc), exc.chinese))
                    return
                except OSError:
                    hint.set_text(tr("Could not save. Retry.", "保存失败，请重试"))
                    return
                dialog.close()
                status.set_text(tr("Saved", "已保存"))

            panel.append(ui.margins(ui.button(tr("Save", "保存"), accept, style="primary"), 10))
            dialog, _ = self.window.modal(
                tr("Save QR code", "保存二维码"), self.dialog, panel=panel, width=700, height=490
            )

        generate = ui.button(tr("Generate", "生成"), start, style="primary")
        save = ui.button(tr("Save PNG", "保存 PNG"), pick)
        save.set_sensitive(False)
        footer.append(generate)
        footer.append(save)
        level.connect("notify::selected", reset)
        scale.connect("value-changed", reset)
        scale.connect("changed", reset)
        src.connect("changed", reset)

        def check_size(b, _where, text, length):
            if length > 1024 or len(contents(b).encode()) + len(text.encode()) > 1024:
                b.stop_emission_by_name("insert-text")
                reset()
                status.set_text(tr("Text exceeds 1024 bytes", "文本超过 1024 字节"))

        src.connect("insert-text", check_size)


class Catalog:
    """Only installed tools are discoverable. Each opens its native editor."""

    def __init__(self, window, ui):
        self.window, self.ui = window, ui
        tr, gtk = ui.tr, ui.gtk
        self.items = [
            (tr("Calculator & converter","计算与换算"),tr("Calculate or convert units","计算器、单位换算"),"accessories-calculator"),
            (tr("Unit converter","单位换算"),tr("Length, time, storage and more","长度、时间、容量等"),"object-flip-horizontal"),
            (tr("JSON formatter","JSON 格式化"),tr("Format, compact and sort","格式化、压缩、排序"),"text-x-generic"),
            (tr("Encoding","文本编码"),"Base64 · URL","insert-text"),
            (tr("File checksum","文件校验"),"SHA-256","document-properties"),
        ]
        if tools.has_qr():
            self.items.append((tr("QR code","二维码"),tr("Generate and save PNG","生成并保存 PNG"),"image-x-generic"))
        self.layout=ui.margins(ui.box(True,12),14)
        self.search=gtk.SearchEntry(placeholder_text=tr("Find tools","查找工具"),halign=gtk.Align.START,width_request=300)
        self.layout.append(self.search)
        self.results=ui.box(True,8)
        self.layout.append(ui.scroll(self.results))
        self.search.connect("search-changed",lambda *_:self.populate())
        self.search.connect("stop-search",lambda *_:self.search.set_text(""))
        self.compact=None
        def resize(layout,_clock):
            small=layout.get_width()<650
            if self.compact!=small:
                self.compact=small
                self.populate()
            return True
        self.layout.add_tick_callback(resize)
        self.populate()

    def launch(self,index):
        tool=Toolbox(self.window,self.ui)
        if index<len(tool.panels):
            tool.selector.set_selected(index)
            tool.dialog.set_title(self.items[index][0])
        else:
            tool.dialog.close()
            self.items=self.items[:5]
            self.populate()

    def populate(self):
        ui,tr=self.ui,self.ui.tr
        ui.clear(self.results)
        q=self.search.get_text().strip().casefold()
        choices=[i for i,(name,description,_) in enumerate(self.items) if i!=1 and q in (name+" "+description+(" "+self.items[1][1] if i==0 else "")).casefold()]
        def item(i,quick=False):
            name,hint,icon=self.items[i]
            b=ui.button(name,lambda:self.launch(i))
            row=ui.box(quick,8)
            row.append(ui.gtk.Image(icon_name=icon+"-symbolic",halign=ui.gtk.Align.START))
            words=ui.box(True,4,hexpand=True)
            words.append(ui.label(name))
            words.append(ui.label(hint,"small"))
            row.append(words)
            if quick:
                row.append(ui.label(tr("Open","打开"),"link-label"))
                b.add_css_class("quick-card")
            else:
                row.append(ui.gtk.Image.new_from_icon_name("go-next-symbolic"))
            b.set_child(row)
            b.set_hexpand(True)
            return b
        if not choices:
            self.results.append(ui.label(tr("No matching tools","没有匹配的工具"),"section"))
            return
        if not q:
            self.results.append(ui.label(tr("Quick tools","快捷工具"),"title"))
            quick = [i for i in (0, 5, 2, 4) if i in choices]
            cards = ui.gtk.Grid(column_homogeneous=True, column_spacing=10, row_spacing=10)
            columns = 2 if self.compact else 4
            for n,i in enumerate(quick):
                cards.attach(item(i,True),n%columns,n//columns,1,1)
            self.results.append(cards)
        self.results.append(ui.label(tr("All tools","全部工具"),"title",margin_top=12))
        self.results.append(ui.label(tr("Utilities","实用工具"),"section"))
        grid=ui.gtk.Grid(column_homogeneous=True,column_spacing=12)
        columns=1 if self.compact else 2
        group = [i for i in (4,2,3,5,0) if i in choices]
        for n,i in enumerate(group):
            grid.attach(item(i),n%columns,n//columns,1,1)
        self.results.append(grid)
