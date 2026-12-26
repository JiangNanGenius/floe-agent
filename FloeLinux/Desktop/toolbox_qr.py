# SPDX-License-Identifier: MPL-2.0
"""Read QR text from one locally chosen image. Only grayscale pixels reach the host."""

from io import BytesIO
import os
import time

from floe_tools import MIB, Problem
from store import Reject, check
from toolbox_checksum import UploadChannel, current, identity
from toolbox_panel import Jobs, contents
from toolbox_photo import choose_local, read_image
import toolbox_timer


class QRChannel(UploadChannel):
    argument = "--qr-read"
    greeting = {"v": 1, "op": "qrRead", "event": "ready"}
    request_limit = MIB
    reply_limit = 4 * MIB
    source = None

    def verify(self):
        super().verify()
        if self.source:
            check(not self.cancel_event.is_set() and time.monotonic() < self.deadline)
            current(self.source)

    def exchange(self, action):
        frame = super().exchange(action)
        if set(frame) == {"error"}:
            if frame["error"] == "limit":
                raise Problem("Too many codes or too much data.", "二维码数量或内容超出限制。")
            if frame["error"] == "unavailable":
                raise Problem("QR reader unavailable.", "二维码识别不可用。")
            raise Problem("Could not read the image. Try another.", "未能读取这张图片，请换一张重试。")
        return frame

    def read(self, source, cancel, advance):
        from PIL import Image

        self.source, self.cancel_event = source, cancel
        self.deadline = time.monotonic() + 20
        self.verify()
        rgba = read_image(source[0], cancel)
        self.verify()
        canvas = Image.new("RGB", rgba.size, "white")
        canvas.paste(rgba, mask=rgba.getchannel("A"))
        pixels = canvas.convert("L").tobytes()
        width, height = canvas.size
        del canvas, rgba
        check(len(pixels) == width * height)
        try:
            self.open()
            with BytesIO(pixels) as stream:
                result = self.upload({"op": "begin", "width": width, "height": height},
                                     stream, None, len(pixels), cancel, advance)
            check(set(result) == {"results"})
            texts = result["results"]
            check(type(texts) is list and len(texts) <= 64)
            check(all(type(t) is str and "\0" not in t and len(t.encode()) <= 8192 for t in texts))
            # One image per process. Do not publish a prefix of a failed or repeated result.
            self.proc.stdin.close()
            self.wait(True, time.monotonic() + 2)
            check(os.read(self.proc.stdout.fileno(), 1) == b"" and self.proc.wait(timeout=2) == 0)
            self.verify()
            return texts
        finally:
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
            self.close()


def available(root):
    try:
        from PIL import Image, ImageOps
        Image.init()
        check({"JPEG", "PNG"} <= Image.OPEN.keys() and callable(ImageOps.exif_transpose))
    except Exception:
        return None
    return toolbox_timer.available(root, QRChannel)


class QRReader:
    def __init__(self, tool, page, root_id):
        self.tool, self.page, self.root_id = tool, page, root_id
        self.index = tool.panels.index(page)
        ui = self.ui = tool.ui
        tr = ui.tr
        self.jobs = Jobs(ui.glib.timeout_add, worker=tool.jobs.worker)
        self.dialog = self.request = self.input = self.results = None
        self.composing = self.inserting = False
        row = ui.box(spacing=6)
        row.append(ui.button(tr("Choose an image to read", "选择图片识别"), self.choose, "image-x-generic"))
        self.stop = ui.button(tr("Cancel", "取消"), self.cancel)
        self.stop.set_visible(False)
        row.append(self.stop)
        self.clear = ui.button(tr("Clear results", "清除结果"), self.reset, "edit-clear", only=True)
        self.clear.set_visible(False)
        row.append(self.clear)
        page.append(row)
        self.status = ui.label("", "small", True)
        self.status.set_visible(False)
        page.append(self.status)
        self.rows = ui.box(True, 10)
        self.viewport = ui.scroll(self.rows)
        self.viewport.set_vexpand(False)
        self.viewport.set_max_content_height(205)
        self.viewport.set_propagate_natural_height(True)
        self.viewport.set_visible(False)
        page.append(self.viewport)
        keys = ui.gtk.EventControllerKey()
        keys.connect("key-pressed", self.key)
        page.add_controller(keys)
        page.connect("unmap", self.leave)

    def key(self, _controller, key, _code, mods):
        gdk = self.ui.gdk
        if (key in (gdk.KEY_o, gdk.KEY_O) and not self.composing
                and mods & self.ui.gtk.accelerator_get_default_mod_mask() == gdk.ModifierType.CONTROL_MASK):
            self.choose()
            return True
        return False

    def active(self):
        return (not self.jobs.closed and not self.tool.jobs.closed and self.tool.index == self.index
                and self.page.get_mapped())

    def message(self, text=""):
        self.status.set_text(text)
        self.status.set_visible(bool(text))

    def cancel(self):
        self.request = None
        self.jobs.cancel()
        self.stop.set_visible(False)
        self.message()

    def leave(self, *_):
        self.cancel()
        if self.dialog:
            self.dialog.close()

    def reset(self):
        self.results = None
        self.ui.clear(self.rows)
        self.viewport.set_visible(False)
        self.clear.set_visible(False)
        self.message()

    def choose(self):
        if not self.active():
            return
        if self.dialog:
            self.dialog.present()
            return
        self.cancel()
        token = self.request = object()
        tr = self.ui.tr

        def valid():
            return self.request is token and self.active()

        def selected(path):
            if not valid():
                return
            if path is None:
                self.request = None
                if self.results == []:
                    self.message(tr("No QR code found", "未发现二维码"))
                return
            self.reset()
            reading = self.request = object()
            try:
                source = path, identity(path.lstat())
            except (OSError, Problem):
                self.request = None
                self.message(tr("Choose a local image.", "请选择本地图片。"))
                return
            pipe = QRChannel(self.tool.window.root, self.root_id)
            self.stop.set_visible(True)
            self.message(tr("Reading image…", "正在读取图片…"))

            def finish(values, error):
                if self.request is not reading or not self.active():
                    return
                self.request = None
                self.stop.set_visible(False)
                if error:
                    self.message(tr(str(error), error.chinese))
                    return
                try:
                    pipe.verify()
                except (OSError, Problem, Reject):
                    self.message(tr("Image changed. Choose it again.", "图片已更改，请重新选择。"))
                    return
                self.show(values)

            self.jobs.run(lambda cancel, progress: pipe.read(source, cancel, progress), finish)

        choose_local(self, tr("Choose an image to read", "选择图片识别"), None, "", selected, valid)

    def show(self, values):
        ui, tr = self.ui, self.ui.tr
        self.results = values
        self.message("" if values else tr("No QR code found", "未发现二维码"))
        for index, text in enumerate(values):
            row = ui.box(spacing=6)
            number = tr("QR code ", "二维码 ") + str(index + 1)
            row.append(ui.label(number, "small", hexpand=True))
            row.append(ui.button(tr("Copy content", "复制内容"), lambda i=index: self.apply(values, i, False)))
            if self.input:
                use = ui.button(tr("Use as input", "用作输入"), lambda i=index: self.apply(values, i, True))
                use.set_sensitive(bool(text))
                row.append(use)
            self.rows.append(row)
            self.rows.append(ui.label(text or tr("Empty text", "空文本"), wrap=True, selectable=True))
        self.clear.set_visible(bool(values))
        self.viewport.set_min_content_height(104 if len(values) == 1 else 205)
        self.viewport.set_visible(bool(values))
        self.viewport.get_vadjustment().set_value(0)

    def apply(self, values, index, use):
        if self.results is not values or not self.active() or self.dialog:
            return
        tr = self.ui.tr
        text = values[index]
        if not use:
            self.page.get_clipboard().set(text)
            self.message(tr("Copied", "已复制"))
        elif text and self.input and not self.composing:
            if contents(self.input.get_buffer()) != text:
                self.inserting = True
                try:
                    self.input.get_buffer().set_text(text)
                finally:
                    self.inserting = False
            self.input.grab_focus()
            self.message()
