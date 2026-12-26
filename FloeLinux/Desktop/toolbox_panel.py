# SPDX-License-Identifier: MPL-2.0
"""Local GTK tools. No conversation, project, permission or device transport."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Event

import floe_tools as tools
import toolbox_wifi
import toolbox_serial

EDIT_LIMIT = 256 * 1024
PREVIEW = 16384


class Jobs:
    """One worker per open toolbox. Only the current operation may update GTK."""

    def __init__(self, timer, *, worker=None):
        self.timer = timer
        self.owns_worker = worker is None
        self.worker = worker or ThreadPoolExecutor(max_workers=1, thread_name_prefix="toolbox")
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
        # cancel() discarded the active job. Allow queued pipe cleanup to run.
        if self.owns_worker:
            self.worker.shutdown(wait=False)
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
    def __init__(self, window, ui, dialog=None, *, timer=None, photo=None, scanner=None, checksum=None,
                 qr_read=None, serial=None):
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
        can_generate = tools.has_qr()
        if can_generate or qr_read:
            names.append(tr("QR code", "二维码"))
            icons.append("image-x-generic")
        self.optional = {}
        if toolbox_wifi.available(ui):
            self.optional["wifi"] = len(names)
            names.append(tr("Wi-Fi diagnostics", "Wi-Fi 诊断"))
            icons.append("network-wireless")
        if photo:
            self.optional["photoMeasure"] = len(names)
            names.append(tr("Photo measure", "图片比例测量"))
            icons.append("image-x-generic")
        if scanner:
            self.optional["scanner"] = len(names)
            names.append(tr("Images to PDF", "图片转 PDF"))
            icons.append("document-new")
        if timer:
            self.optional["timer"] = len(names)
            names.append(tr("Stopwatch and timers", "秒表与倒计时"))
            icons.append("alarm")
        if serial is not None:
            self.optional["serial"] = len(names)
            names.append(tr("Serial tools", "串口工具"))
            icons.append("applications-utilities")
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
        self.text(2, False)
        self.text(3, True)
        if not checksum:
            self.checksum(self.panels[4])
        self.reader = None
        if qr_read:
            from toolbox_qr import QRReader
            self.reader = QRReader(self, self.panels[5], qr_read)
        if can_generate:
            self.qr(self.panels[5])

        def switch(*_):
            idx = self.selector.get_selected()
            if idx >= len(names):
                return
            if self.index == 4 and idx != self.index and self.hash_page:
                self.hash_page.leave()
            elif self.jobs.pending:
                self.jobs.cancel()
                self.interrupt[self.index]()
            if idx != self.index and hasattr(self, "math"):
                self.math.leave()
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
            self.math.layout()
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
        from toolbox_calculator import Calculator
        self.math = Calculator(self)
        if "wifi" in self.optional:
            toolbox_wifi.WiFiPage(self, self.optional["wifi"])
        self.photo = None
        if photo:
            from toolbox_photo import PhotoPage
            self.photo = PhotoPage(self, self.panels[self.optional["photoMeasure"]], photo)
        self.scanner = None
        if scanner:
            from toolbox_scan import ScanPage
            self.scanner = ScanPage(self, self.panels[self.optional["scanner"]], scanner)
        self.timer = None
        if timer:
            from toolbox_timer import TimerPage
            self.timer = TimerPage(self, self.panels[self.optional["timer"]], timer)

        if serial is not None:
            toolbox_serial.SerialPage(self, self.optional["serial"], serial)

        self.hash_page = None
        if checksum:
            from toolbox_checksum import ChecksumPage
            self.hash_page = ChecksumPage(self, checksum)
        if self.reader:
            self.dialog.connect("close-request", self.reader.jobs.close)
            self.dialog.connect("unrealize", self.reader.jobs.close)
        self.dialog.connect("close-request", self.jobs.close)
        self.dialog.connect("unrealize", self.jobs.close)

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
            fits = len(value.encode()) <= EDIT_LIMIT
            notice = ""
            if not fits:
                notice = tr("Over 256 KiB · Copy for full text", "超过 256 KiB · 可复制全文")
            elif len(value) > PREVIEW:
                notice = tr("Preview · Actions use the full result", "部分预览 · 操作使用完整结果")
            out.update(value, notice)
            dst.set_text(value[:PREVIEW])
            replace.set_sensitive(bool(value) and fits)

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

        def edited(*_):
            nonlocal original
            original = None
            undo.set_sensitive(False)
            reset()

        def apply():
            nonlocal original
            if self.index != index or not out.value or not replace.get_sensitive():
                return
            mode = action.get_selected()
            previous = contents(src), mode
            src.set_text(out.value)
            if encoding:
                # Each adjacent pair in the picker is encode, decode.
                action.set_selected(mode ^ 1)
            # set_text emits changed synchronously. Keep only this replacement.
            original = previous
            undo.set_sensitive(True)

        def revert():
            if self.index != index or original is None:
                return
            text, mode = original
            src.set_text(text)
            action.set_selected(mode)

        run = ui.button(tr("Run", "执行"), execute, style="primary")
        cancel = ui.button(tr("Cancel", "取消"), stop)
        replace = ui.button(tr("Use as input", "用作输入"), apply)
        undo = ui.button(tr("Undo", "撤销"), revert, "edit-undo", only=True)
        undo.set_sensitive(False)
        row.append(run)
        row.append(cancel)
        out.row.append(replace)
        out.row.append(undo)
        src.connect("changed", edited)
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
        if self.reader:
            self.reader.input = page.get_last_child().get_child()
            self.reader.input.connect("preedit-changed",
                                      lambda _, text: setattr(self.reader, "composing", bool(text)))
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
            text = contents(src)
            too_long = len(text.encode()) > 1024
            generate.set_sensitive(not self.reader or (bool(text) and not too_long))
            if too_long:
                status.set_text(tr("Generation requires 1024 bytes or less.", "生成内容不能超过 1024 字节。"))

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
        if self.reader:
            generate.set_sensitive(False)
        save = ui.button(tr("Save PNG", "保存 PNG"), pick)
        save.set_sensitive(False)
        footer.append(generate)
        footer.append(save)
        level.connect("notify::selected", reset)
        scale.connect("value-changed", reset)
        scale.connect("changed", reset)
        src.connect("changed", reset)

        def check_size(b, _where, text, length):
            limit = 8192 if self.reader and self.reader.inserting else 1024
            if length > limit or len(contents(b).encode()) + len(text.encode()) > limit:
                b.stop_emission_by_name("insert-text")
                reset()
                status.set_text(tr(f"Text exceeds {limit} bytes", f"文本超过 {limit} 字节"))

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
        self.active = self.timer = self.photo = self.scanner = self.checksum = self.qr_read = None
        self.serial = self.serial_request = None
        self.optional = {}
        self.has_qr = len(self.items) == 6
        if toolbox_wifi.available(ui):
            self.optional["wifi"] = len(self.items)
            self.items.append((tr("Wi-Fi diagnostics", "Wi-Fi 诊断"),
                               tr("Wireless status and link rate", "无线状态和链路速率"), "network-wireless"))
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

        def probe():
            from toolbox_timer import available
            from toolbox_photo import available as photo_available
            from toolbox_scan import available as scan_available
            from toolbox_checksum import available as checksum_available
            from toolbox_qr import available as qr_available
            return (available(window.root), photo_available(window.root), scan_available(window.root),
                    checksum_available(window.root), qr_available(window.root))

        def ready(result):
            if not result:
                return
            self.timer, self.photo, self.scanner, self.checksum, self.qr_read = result
            if self.qr_read:
                hint = (tr("Read and generate QR codes", "识别与生成二维码") if self.has_qr
                        else tr("Read QR codes in images", "识别图片中的二维码"))
                if not self.has_qr:
                    self.optional = {key: value + 1 for key, value in self.optional.items()}
                self.items[5:5 + int(self.has_qr)] = [(tr("QR code", "二维码"), hint, "image-x-generic")]
                self.has_qr = True
            if self.checksum:
                self.items[4] = (self.items[4][0], tr("File or text · SHA-256 and more", "文件或文本 · SHA-256 等"),
                                 "document-properties")
            if self.photo:
                self.optional["photoMeasure"] = len(self.items)
                self.items.append((tr("Photo measure", "图片比例测量"),
                                   tr("Measure from a known length", "按已知长度测量图片"), "image-x-generic"))
            if self.scanner:
                self.optional["scanner"] = len(self.items)
                self.items.append((tr("Images to PDF", "图片转 PDF"),
                                   tr("Arrange images and export PDF or PNG", "排列图片，导出 PDF 或单页 PNG"),
                                   "document-new"))
            if self.timer:
                self.optional["timer"] = len(self.items)
                self.items.append((tr("Stopwatch and timers", "秒表与倒计时"),
                                   tr("Track laps and countdowns", "分段计时、倒计时"), "alarm"))
            if self.optional or self.checksum or self.qr_read:
                self.populate()

        self.layout.connect("map", self.check_serial)
        self.layout.connect("unmap", self.leave)
        window.async_call(probe, ready)

    def leave(self, *_):
        self.serial_request = None
        if self.serial is not None:
            self.serial = None
            old = self.optional.pop("serial")
            self.items.pop(old)
            self.optional = {k: i - int(i > old) for k, i in self.optional.items()}
            self.populate()

    def check_serial(self, *_):
        request = self.serial_request = object()

        def checked(program):
            if (request is not self.serial_request or self.window.closed
                    or not self.layout.get_mapped()):
                return
            self.serial_request = None
            if program is None or self.serial is not None:
                return
            self.serial = program
            tr = self.ui.tr
            self.optional["serial"] = len(self.items)
            self.items.append((tr("Serial tools", "串口工具"),
                               tr("Configure a serial connection in PuTTY", "在 PuTTY 中设置串口连接"),
                               "applications-utilities"))
            self.populate()

        self.window.async_call(toolbox_serial.probe, checked)

    def defer_close(self):
        if self.active and self.active.scanner and self.active.scanner.defer_close(self.window.win.close):
            return True
        return bool(self.active and self.active.timer and self.active.timer.defer_close(self.window.win.close))

    def launch(self,index):
        if self.active and self.active.dialog.get_visible() is True:
            self.active.dialog.present()
            return
        if self.has_qr and index == 5 and not self.qr_read and not tools.has_qr():
            self.items.pop(5)
            self.has_qr = False
            self.optional = {key: value - 1 for key, value in self.optional.items()}
            self.populate()
            return
        tool = self.active = Toolbox(self.window, self.ui, timer=self.timer, photo=self.photo,
                                     scanner=self.scanner, checksum=self.checksum, qr_read=self.qr_read,
                                     serial=self.serial)
        tool.dialog.connect("unrealize", lambda *_: self.dismiss(tool))
        index_in_tool = next((tool.optional[key] for key, value in self.optional.items()
                              if index == value), index)
        tool.selector.set_selected(index_in_tool)
        tool.dialog.set_title(self.items[index][0])

    def dismiss(self, tool):
        if self.active is tool:
            self.active = None

    def populate(self):
        ui,tr=self.ui,self.ui.tr
        ui.clear(self.results)
        q=self.search.get_text().strip().casefold()
        group = tr("Utilities", "实用工具")
        measure = tr("Measure and explore", "测量与定位")
        photo = self.optional.get("photoMeasure")
        choices = []
        # Use the same tool identifiers and group lookup as the shared toolbox directory.
        hash_terms = "hash"
        if self.checksum:
            hash_terms += " checksum 摘要 哈希 sha-512 sha-1 sha256 sha512 sha1 md5 crc32 crc-32"
        entries = [(4, hash_terms), (2, "json"), (3, "encoding")]
        if self.has_qr:
            entries.append((5, "qr read qr code 识别 读码" if self.qr_read else "qr"))
        entries.append((0, "calculator"))
        if "wifi" in self.optional:
            aliases = " ".join(f"{name} diagnostics {name} 诊断 {name}诊断"
                               for name in ("wifi", "wi-fi", "wi‐fi", "wi‑fi", "wi–fi", "wi－fi"))
            entries.append((self.optional["wifi"], "wifi wi-fi wi‑fi wireless diagnostics 无线 诊断 链路速率 " + aliases))
        if self.scanner:
            entries.append((self.optional["scanner"], "scanner scan document pages png pdf 扫描 文档 图片 页序"))
        if self.timer:
            entries.append((self.optional["timer"], "timer stopwatch countdown 秒表 计时器 倒计时"))
        if "serial" in self.optional:
            entries.append((self.optional["serial"], "serial tools serial port putty 串口工具 串口助手"))
        if self.photo:
            entries.insert(0, (photo, "photoMeasure photo measure image length area angle 图片测量 标定 长度 面积 角度".casefold()))
        for i, key in entries:
            # The combined card has two existing panels. A converter search opens the second.
            if i == 0 and q not in key and q in " ".join((*self.items[1][:2], "convert units")).casefold():
                choices.append(1)
                continue
            title, hint, _ = self.items[i]
            if q in " ".join((title, hint, key, measure if i == photo else group)).casefold():
                choices.append(i)

        def item(i,quick=False):
            name,hint,icon=self.items[i]
            # Optional pages can move when QR support changes or checks finish out of order.
            key = next((k for k, pos in self.optional.items() if pos == i), None)
            approval = self.serial

            def show():
                if key == "serial" and (approval is not self.serial or not self.layout.get_mapped()):
                    return
                if key is not None:
                    if key in self.optional:
                        self.launch(self.optional[key])
                elif i != 5 or self.has_qr:
                    self.launch(i)

            b=ui.button(name,show)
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
            quick = [i for i in (0, 5, 2, 4) if i in choices and (i != 5 or self.has_qr)]
            cards = ui.gtk.Grid(column_homogeneous=True, column_spacing=10, row_spacing=10)
            columns = 2 if self.compact else 4
            for n,i in enumerate(quick):
                cards.attach(item(i,True),n%columns,n//columns,1,1)
            self.results.append(cards)
        heading = tr("Results", "搜索结果") if q else tr("All tools", "全部工具")
        self.results.append(ui.label(heading, "title", margin_top=12))
        if photo in choices:
            self.results.append(ui.label(measure, "section"))
            self.results.append(item(photo))
            choices.remove(photo)
        if not choices:
            return
        self.results.append(ui.label(group, "section"))
        grid=ui.gtk.Grid(column_homogeneous=True,column_spacing=12)
        columns=1 if self.compact else 2
        for n,i in enumerate(choices):
            grid.attach(item(i),n%columns,n//columns,1,1)
        self.results.append(grid)
