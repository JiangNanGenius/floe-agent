# SPDX-License-Identifier: MPL-2.0
"""Local image I/O for the photo workbench. Coordinates and readouts belong to Swift."""

from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
from io import BytesIO
from pathlib import Path

import creative_store as store
from floe_tools import Problem
from store import check, uid
import toolbox_timer


def read_image(path, cancelled):
    if cancelled.is_set():
        return
    try:
        raw = store.read_local(path, 12 * store.MIB)
        if not cancelled.is_set():
            return store.image(raw, strict_orientation=True)[1]
    except (OSError, ValueError) as exc:
        raise Problem("Choose a valid still PNG or JPEG within the size limit.",
                      "请选择大小符合限制的 PNG 或 JPEG 静态图片。") from exc


def save_png(path, rendered, cancelled):
    """Encode the whole annotated frame, never a screenshot of the viewport."""
    if cancelled.is_set():
        return
    try:
        store.check(rendered.mode in ("RGB", "RGBA") and max(rendered.size) <= 2048
                    and 0 < rendered.width * rendered.height <= store.MAX_PIXELS, "image")
        output = rendered.copy()
        output.info.clear()
        with BytesIO() as data:
            output.save(data, "PNG")
            store.export_new(path, data.getvalue(), ".png", cancelled)
    except FileExistsError as exc:
        raise Problem("Choose a new filename.", "文件已存在，请换一个文件名。") from exc
    except (OSError, ValueError) as exc:
        raise Problem("Could not save the image.", "图片保存失败。") from exc


def choose_local(owner, title, suffix, default, selected, current, *, images_only=True):
    """One native local chooser. Deliver a path or cancellation exactly once."""
    ui = owner.tool.ui
    gtk, tr = ui.gtk, ui.tr
    panel = ui.box(True, 8)
    picker = gtk.FileChooserWidget(action=gtk.FileChooserAction.SAVE if suffix
                                   else gtk.FileChooserAction.OPEN, vexpand=True)
    if suffix:
        picker.set_current_name(default + suffix)
    elif images_only:
        images = gtk.FileFilter()
        images.set_name("PNG / JPEG")
        for ext in ("png", "jpg", "jpeg"):
            images.add_suffix(ext)
        picker.add_filter(images)
    panel.append(picker)
    hint = ui.label("", wrap=True)
    panel.append(hint)

    def accept():
        if owner.dialog is not dialog or not dialog.get_visible() or not owner.active():
            return
        if not current():
            dialog.close()
            return
        target = picker.get_file()
        path = target.get_path() if target and target.is_native() else None
        if not path or (suffix and Path(path).suffix.lower() != suffix):
            hint.set_text(tr("Choose a new local file", "请选择本地新文件") + " (" + suffix + ")" if suffix
                          else tr("Choose a local image.", "请选择本地图片。") if images_only
                          else tr("Choose a local file.", "请选择本地文件。"))
            return
        owner.dialog = None
        dialog.close()
        selected(Path(path))

    def dismissed(*_):
        if owner.dialog is dialog:
            owner.dialog = None
            selected(None)

    row = ui.box(spacing=8)
    row.append(ui.button(tr("Cancel", "取消"), lambda: dialog.close()))
    row.append(ui.button(tr("Save", "保存") if suffix else tr("Open", "打开"), accept, style="primary"))
    panel.append(ui.margins(row, 10))
    dialog, _ = owner.tool.window.modal(title, owner.tool.dialog, panel=panel, width=700, height=490)
    owner.dialog = dialog
    dialog.connect("unrealize", dismissed)


class PhotoFiles:
    """snapshot reads one immutable Python object, never GTK state."""

    def __init__(self, tool, page, status, loaded, snapshot):
        self.tool, self.page, self.status, self.loaded = tool, page, status, loaded
        self.snapshot = snapshot
        self.index = tool.panels.index(page)
        self.dialog = None
        self.busy = False
        self.on_busy = lambda: None
        tool.interrupt[self.index] = self.cancel
        page.connect("unmap", self.cancel)

    def active(self):
        return (not self.tool.jobs.closed and self.tool.index == self.index
                and self.page.get_mapped())

    def cancel(self, *_):
        if self.dialog is not None:
            self.dialog.close()
        if self.busy:
            self.tool.jobs.cancel()
            self.busy = False
            self.on_busy()
            self.status.set_text("")

    def choose(self, render=None, *, csv=False):
        if not self.active():
            return
        if self.dialog is not None:
            self.dialog.present()
            return
        self.cancel()
        tr = self.tool.ui.tr
        saving = csv or render is not None
        suffix = (".csv" if csv else ".png") if saving else None
        title = tr("Export annotated PNG", "导出标注 PNG") if saving else tr("Open image", "打开图片")
        if csv:
            title = tr("Export measurements", "导出测量表")
        source = self.snapshot()

        def selected(path):
            if path and self.active() and source is self.snapshot():
                self.start(path, render, csv=csv)

        choose_local(self, title, suffix, "Floe-Measurement", selected, lambda: self.snapshot() is source)

    def start(self, path, render=None, *, csv=False):
        if not self.active():
            return
        tr = self.tool.ui.tr
        snapshot = self.snapshot
        source = snapshot()
        self.busy = True
        self.on_busy()
        self.status.set_text(tr("Opening…", "正在打开…") if not csv and render is None
                             else tr("Saving…", "正在保存…"))

        def work(cancelled, _progress):
            if not csv and render is None:
                return read_image(path, cancelled)
            # Also recheck after encoding, in export_new just before publication.
            class Cancelled:
                @staticmethod
                def is_set():
                    return cancelled.is_set() or snapshot() is not source

            if Cancelled.is_set():
                return
            if csv:
                try:
                    store.publish_new(path, source[1]["csv"].encode("utf-8"), Cancelled)
                except FileExistsError as exc:
                    raise Problem("Choose a new filename.", "文件已存在，请换一个文件名。") from exc
                return
            return save_png(path, render(source), Cancelled)

        def finish(value, error):
            self.busy = False
            self.on_busy()
            if not self.active() or self.snapshot() is not source:
                return
            if error:
                self.status.set_text(tr(str(error), error.chinese))
            elif csv or render is not None:
                self.status.set_text(tr("Saved", "已保存"))
            elif value is not None:
                self.status.set_text("")
                self.loaded(value)

        self.tool.jobs.run(work, finish)


class PhotoChannel(toolbox_timer.Channel):
    argument = "--photo-measure"
    greeting = {"v": 1, "op": "photoMeasure", "event": "ready"}

    def request(self, action):
        try:
            if self.proc is None:
                check(action["op"] == "image")
                self.open()
            frame = self.exchange(action)
            if "error" in frame:
                check(set(frame) == {"error"} and isinstance(frame["error"], str))
                return frame
            check(uid(frame["imageID"]) == action["imageID"])
            check(frame["mode"] in MODES and frame["unit"] in UNITS)
            check(type(frame["labels"]) is dict and type(frame["primitives"]) is list)
            check(len(frame["vertices"]) <= 64 and len(frame["referencePoints"]) <= 2)
            check(all(type(frame[k]) is bool for k in ("hasCalibration", "canExportPNG", "canExportCSV")))
            check(frame["transform"]["scale"] > 0)
            if action["op"] == "csv":
                check(frame["canExportCSV"] and isinstance(frame["csv"], str))
            return frame
        except Exception:
            self.close()
            raise


MODES = ("length", "area", "angle")
UNITS = ("millimeter", "centimeter", "meter", "inch")


@lru_cache(maxsize=1)
def label_font():
    return store.font_for(13)


def available(root):
    try:
        from PIL import Image, ImageDraw, ImageOps
        label_font()
        Image.init()
        if not {"PNG", "JPEG"} <= Image.OPEN.keys() or "PNG" not in Image.SAVE:
            return None
    except Exception:
        return None
    return toolbox_timer.available(root, channel=PhotoChannel)


def paint(snapshot, viewport=None):
    """Place the host's drawing primitives. Only the display uses the view transform."""
    from PIL import Image, ImageDraw

    image, frame = snapshot
    if viewport:
        transform = frame["transform"]
        x, y = transform["offset"]["x"], transform["offset"]["y"]
        scale = transform["scale"]
        output = image.transform(viewport, Image.Transform.AFFINE,
                                 (1/scale, 0, -x/scale, 0, 1/scale, -y/scale),
                                 resample=Image.Resampling.BILINEAR)
    else:
        output = image.copy()
        output.thumbnail((2048, 2048), Image.Resampling.LANCZOS)
        x = y = 0
        scale = output.width / image.width

    def at(point):
        return round(x + scale * point["x"]), round(y + scale * point["y"])

    draw = ImageDraw.Draw(output)
    for item in frame["primitives"]:
        color = "#ffac10" if item["role"] == "reference" else "#1683ff"
        a, b = at(item["a"])
        if item["kind"] == "segment":
            draw.line(((a, b), at(item["b"])), fill=color, width=3)
        elif item["kind"] == "marker":
            draw.ellipse((a-5, b-5, a+5, b+5), fill=color, outline="white", width=2)
        elif item["kind"] == "label":
            font, text = label_font(), item["text"]
            left, top, right, bottom = draw.textbbox((0, 0), text, font=font)
            width, height = right-left+12, bottom-top+8
            a = max(0, min(output.width-width, a-width//2))
            b = max(0, min(output.height-height, b-height-8))
            draw.rounded_rectangle((a, b, a+width, b+height), radius=5, fill="#182536")
            draw.text((a+6-left, b+4-top), text, font=font, fill="white")
    return output


class PhotoPage:
    """One in-memory image, one pipe, and one in-flight action."""

    def __init__(self, tool, page, identity):
        from toolbox_panel import dropdown, entry

        self.ui = ui = tool.ui
        gtk, tr = ui.gtk, ui.tr
        self.page = page
        self.pipe = PhotoChannel(tool.window.root, identity)
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="photo")
        self.closed = self.updating = self.exporting = False
        self.pending = self.source = self.pointer = self.size = None
        self.moves = []
        self.status = ui.label("", "small", True, height_request=36)
        self.files = PhotoFiles(tool, page, self.status, self.load, lambda: self.source)
        row = ui.box(spacing=6)
        self.pick = ui.button(tr("Open image", "打开图片"), self.files.choose, "document-open")
        row.append(self.pick)
        row.append(ui.box(hexpand=True))
        self.zoom_out = ui.button(tr("Zoom out", "缩小"), lambda: self.zoom(0.8), "zoom-out", only=True)
        self.zoom_in = ui.button(tr("Zoom in", "放大"), lambda: self.zoom(1.25), "zoom-in", only=True)
        self.fit = ui.button(tr("Fit image", "适应窗口"), lambda: self.send("fit"), "zoom-fit-best", only=True)
        self.png = ui.button(tr("Export annotated PNG", "导出标注 PNG"),
                             lambda: self.files.choose(paint), "document-save-as", only=True)
        self.csv = ui.button(tr("Export CSV", "导出 CSV"), lambda: self.send("csv"), "x-office-spreadsheet", only=True)
        for button in (self.zoom_out, self.zoom_in, self.fit, self.png, self.csv):
            row.append(button)
        page.append(row)
        self.area = gtk.DrawingArea(content_height=254, hexpand=True, vexpand=True)
        layer = gtk.Overlay(child=self.area)
        layer.add_css_class("compose")
        self.picture = gtk.Picture(can_shrink=True, can_target=False)
        layer.add_overlay(self.picture)
        self.hint = ui.label(tr("Choose a photo with a known reference length.", "选择一张有已知参照长度的图片。"),
                             "small", True, halign=gtk.Align.CENTER, can_target=False)
        layer.add_overlay(self.hint)
        page.append(layer)
        drag = gtk.GestureDrag()
        drag.connect("drag-begin", self.down)
        drag.connect("drag-update", lambda _, x, y: self.move(x, y, "move"))
        drag.connect("drag-end", lambda _, x, y: self.move(x, y, "up"))
        drag.connect("cancel", self.cancel_drag)
        self.area.add_controller(drag)
        motion = gtk.EventControllerMotion()
        self.hover = None
        motion.connect("motion", lambda _, x, y: setattr(self, "hover", (x, y)))
        motion.connect("leave", lambda *_: setattr(self, "hover", None))
        self.area.add_controller(motion)
        wheel = gtk.EventControllerScroll.new(gtk.EventControllerScrollFlags.VERTICAL |
                                               gtk.EventControllerScrollFlags.DISCRETE)
        wheel.connect("scroll", lambda _, dx, dy: self.zoom(1.25 if dy < 0 else 0.8, self.hover))
        self.area.add_controller(wheel)

        self.info = ui.label("", "small", True)
        page.append(self.info)
        row = ui.box(spacing=6)
        self.length = entry(ui, tr("Reference length", "参考长度"))
        self.length.set_width_chars(7)
        self.length.set_max_length(40)
        self.unit = dropdown(ui, tr("Unit", "单位"), ("mm", "cm", "m", "in"))
        self.unit.set_selected(1)
        self.apply = ui.button(tr("Apply", "应用"), self.calibrate, style="primary")
        self.reset = ui.button(tr("Recalibrate", "重新标定"), lambda: self.send("recalibrate"))
        for widget in (self.length, self.unit, self.apply, self.reset):
            row.append(widget)
        page.append(row)
        row = ui.box(spacing=6)
        self.mode = dropdown(ui, tr("Mode", "方式"), (tr("Length", "长度"), tr("Area", "面积"), tr("Angle", "角度")))
        self.results = ui.label("", wrap=True, hexpand=True)
        self.undo = ui.button(tr("Undo", "撤销"), lambda: self.send("undo"), "edit-undo", only=True)
        self.clear = ui.button(tr("Clear points", "清除测量点"), lambda: self.send("clear"), "edit-clear", only=True)
        for widget in (self.mode, self.results, self.undo, self.clear):
            row.append(widget)
        page.append(row)
        row = ui.box(spacing=6)
        self.status.set_hexpand(True)
        row.append(self.status)
        self.stop = ui.button(tr("Cancel", "取消"), self.files.cancel)
        row.append(self.stop)
        page.append(row)
        self.files.on_busy = self.sync
        self.length.connect("activate", self.calibrate)
        self.length.connect("changed", self.sync)
        self.mode.connect("notify::selected", lambda *_: self.change("mode", self.mode, MODES))
        self.unit.connect("notify::selected", lambda *_: self.change("unit", self.unit, UNITS))
        self.area.connect("resize", self.resize)
        page.connect("unmap", self.hide)
        page.connect("map", self.show)
        tool.dialog.connect("unrealize", self.shutdown)
        self.sync()

    def hide(self, *_):
        self.exporting = False
        self.cancel_drag()

    def show(self, *_):
        if self.source and not self.pending:
            self.resize()
        self.sync()

    def viewport(self):
        return self.area.get_width(), self.area.get_height()

    def resize(self, *_):
        size = self.viewport()
        if (self.source and self.size != size and min(size) > 0 and not self.pointer
                and not self.pending and not self.files.busy and not self.files.dialog):
            self.send("viewport", viewWidth=size[0], viewHeight=size[1])

    def load(self, image):
        width, height = self.viewport()
        self.send("image", image, width=image.width, height=image.height,
                  viewWidth=width, viewHeight=height, mode=MODES[self.mode.get_selected()],
                  unit=UNITS[self.unit.get_selected()])

    def change(self, op, control, values):
        if (not self.updating and self.source and control.get_selected() < len(values)
                and values[control.get_selected()] != self.source[1][op]):
            self.send(op, **{op: values[control.get_selected()]})

    def calibrate(self, *_):
        if self.apply.get_sensitive():
            self.send("apply", value=self.length.get_text())

    def down(self, gesture, x, y):
        if (self.page.get_mapped() and self.source and not self.pending
                and not self.files.busy and not self.files.dialog):
            self.pointer = (x, y)
            self.send("down", x=x, y=y)

    def move(self, dx, dy, op):
        if self.pointer is None:
            return
        x, y = self.pointer
        if op == "up":
            self.pointer = None
        event = op, dict(x=x+dx, y=y+dy)
        if not self.pending:
            self.send(op, **event[1])
        elif op == "move" and len(self.moves) >= 2:
            self.moves[-1] = event
        else:
            self.moves.append(event)

    def cancel_drag(self, *_):
        if self.pointer is not None:
            self.pointer = None
            self.moves.clear()
            if self.pending:
                self.moves.append(("cancel", {}))
            else:
                self.send("cancel")

    def zoom(self, factor, point=None):
        if not self.source or self.pointer or self.files.busy:
            return False
        x, y = point or (self.area.get_width()/2, self.area.get_height()/2)
        self.send("zoom", x=x, y=y, factor=factor)
        return True

    def send(self, op, image=None, **args):
        if self.closed or self.pending or self.files.busy or self.files.dialog:
            return
        # A release already received by GTK must finish on its original image,
        # even if the user hides the page while down/move is in flight.
        if op not in ("move", "up", "cancel") and not self.page.get_mapped():
            return
        if image is None:
            if self.source is None:
                return
            image, old = self.source
            ident = old["imageID"]
        else:
            ident = uid()
        size = self.viewport() if op in ("image", "viewport") else self.size

        def run():
            frame = self.pipe.request(dict(op=op, imageID=ident, **args))
            if "error" in frame:
                return frame, None
            pixels = paint((image, frame), size).tobytes()
            return frame, pixels

        self.pending = self.worker.submit(run)
        self.exporting = op == "csv"
        self.sync()
        self.pending.add_done_callback(lambda f: self.ui.glib.idle_add(self.finish, f, op, image, size))

    def finish(self, future, op, image, size):
        if self.closed or future is not self.pending:
            return False
        tr, gdk = self.ui.tr, self.ui.gdk
        self.pending = None
        if future.exception():
            self.source = self.pointer = self.size = None
            self.moves.clear()
            self.picture.set_paintable(None)
            self.status.set_text(tr("Open the image again to measure.", "请重新打开图片测量。"))
            self.sync()
            return False
        frame, pixels = future.result()
        if "error" in frame:
            self.moves.clear()
            self.pointer = None
            self.status.set_text({
                "tooManyPoints": tr("Use up to 64 points.", "最多可放置 64 个测量点。"),
                "invalidLength": tr("Enter a positive length.", "请输入正数长度。"),
                "zeroDistance": tr("Move the reference points apart.", "请拉开两个参照点。"),
            }.get(frame["error"], tr("Check the points and try again.", "请检查测量点后重试。")))
            self.sync()
            return False
        self.source = image, frame
        if op in ("image", "recalibrate"):
            self.length.set_text("")
        self.size = size
        self.status.set_text("")
        self.picture.set_paintable(gdk.MemoryTexture.new(*size, gdk.MemoryFormat.R8G8B8A8,
                                                       self.ui.glib.Bytes.new(pixels), 4 * size[0]))
        if self.moves:
            cmd, args = self.moves.pop(0)
            self.send(cmd, **args)
        else:
            self.sync()
            if self.exporting and self.page.get_mapped():
                self.files.choose(csv=True)
            else:
                self.resize()
        return False

    def sync(self, *_):
        if self.closed:
            return
        tr = self.ui.tr
        idle = not (self.pending or self.pointer or self.files.busy)
        self.stop.set_visible(self.files.busy)
        self.pick.set_sensitive(not self.pending and not self.pointer)
        self.hint.set_visible(not self.source)
        frame = self.source[1] if self.source else {}
        refs, points = frame.get("referencePoints", []), frame.get("vertices", [])
        labels = frame.get("labels", {})
        calibrated = frame.get("hasCalibration", False)
        self.updating = True
        if frame and not self.pending:
            self.unit.set_selected(UNITS.index(frame["unit"]))
            self.mode.set_selected(MODES.index(frame["mode"]))
        self.updating = False
        self.mode.set_sensitive(idle and calibrated)
        self.unit.set_sensitive(idle)
        self.length.set_sensitive(idle and len(refs) == 2)
        self.apply.set_sensitive(self.length.get_sensitive() and bool(self.length.get_text().strip()))
        self.reset.set_sensitive(idle and bool(refs or points))
        self.undo.set_sensitive(idle and bool(refs or points))
        self.clear.set_sensitive(idle and bool(points))
        for btn in (self.fit, self.zoom_in, self.zoom_out):
            btn.set_sensitive(idle and bool(frame))
        self.png.set_sensitive(idle and frame.get("canExportPNG", False))
        self.csv.set_sensitive(idle and frame.get("canExportCSV", False))
        if calibrated:
            self.info.set_text(tr("Reference length ", "参照长度 ") + labels["lengthMeters"]
                               + tr("   ·   Per pixel ", "   ·   每像素 ") + labels["metersPerPixel"])
        else:
            self.info.set_text((tr("Place two reference points", "放置两个参照点") + f"  {len(refs)}/2") if frame else "")
        mode = frame.get("mode")
        if mode == "length":
            result = labels.get("total", "")
            parts = labels.get("segmentLengths", ())
            if len(parts) > 1:
                result += "   ·   " + "  +  ".join(parts)
        elif mode == "area":
            result = labels.get("area", "")
        else:
            result = "  ·  ".join(labels.get("angles", ()))
        self.results.set_text((result or "—") if calibrated else "")

    def shutdown(self, *_):
        if self.closed:
            return
        self.closed = True
        self.files.cancel()
        self.moves.clear()
        self.source = None
        self.picture.set_paintable(None)
        self.worker.submit(self.pipe.close)
        self.worker.shutdown(wait=False)
