# SPDX-License-Identifier: MPL-2.0
"""One in-memory document per toolbox. Swift owns order, page layout and export tickets."""

from concurrent.futures import ThreadPoolExecutor
from threading import Event

from floe_tools import Problem
from store import check, uid
import scan_files
from toolbox_photo import choose_local
import toolbox_timer


class ScanChannel(toolbox_timer.Channel):
    argument = "--scan-document"
    greeting = {"v": 1, "op": "scanDocument", "event": "ready"}
    reply_limit = 64 * 1024

    def request(self, frame, op, **args):
        try:
            if frame is None:
                check(op == "read" and self.proc is None)
                self.open()
            else:
                check(self.proc is not None)
                args["revision"] = frame["revision"]
            result = self.exchange(dict(op=op, **args))
            if "error" in result:
                check(op != "read" and result["error"] in ("invalid", "limit", "stale", "unavailable"))
                return result
            result["revision"] = uid(result["revision"])
            pages = result["pages"]
            check(isinstance(pages, list) and len(pages) <= 24)
            for page in pages:
                page["id"] = uid(page["id"])
                check(all(type(page[k]) is int and page[k] > 0 for k in ("width", "height")))
                check(all(type(page[k]) in (float, int) and page[k] > 0 for k in ("pageWidth", "pageHeight")))
            ids = [p["id"] for p in pages]
            check(len(ids) == len(set(ids)))
            if op == "read":
                check(not pages)
            elif op in ("append", "remove", "move"):
                check(result["revision"] != frame["revision"])
                old = {p["id"]: p for p in frame["pages"]}
                if op == "append":
                    check(pages[:-1] == frame["pages"] and ids[-1] not in old)
                    check(all(pages[-1][k] == args[k] for k in ("width", "height")))
                else:
                    if op == "remove":
                        del old[args["pageID"]]
                    check({p["id"]: p for p in pages} == old)
            else:
                check(result["revision"] == frame["revision"] and pages == frame["pages"])
            if op in ("prepare", "claim"):
                plan = result["export"]
                plan["requestID"] = uid(plan["requestID"])
                plan["pageIDs"] = [uid(key) for key in plan["pageIDs"]]
                if op == "prepare":
                    check(plan["format"] == args["format"])
                    check(plan["pageIDs"] == ([args["pageID"]] if "pageID" in args else ids))
            return result
        except Exception:
            self.close()
            raise


def available(root):
    try:
        from PIL import Image, PdfParser
        Image.init()
        check("PNG" in Image.SAVE and {"JPEG", "PNG"} <= Image.OPEN.keys())
        # Check the installed writer actually honors independent page sizes and alpha.
        image = Image.new("RGBA", (8, 4))
        pages = [dict(id=i, width=8, height=4, pageWidth=72, pageHeight=h)
                 for i, h in enumerate((36, 37))]
        raw = scan_files.encode(pages, [image, image], dict(format="pdf", pageIDs=[0, 1]), lambda: None)
        with PdfParser.PdfParser(buf=raw) as pdf:
            check([pdf.read_indirect(p)[b"MediaBox"][2:] for p in pdf.pages] == [[72, 36], [72, 37]])
    except Exception:
        return None
    return toolbox_timer.available(root, ScanChannel)


class ScanPage:
    def __init__(self, tool, page, identity):
        self.ui = ui = tool.ui
        self.tool, self.page = tool, page
        self.pipe = ScanChannel(tool.window.root, identity)
        self.worker = ThreadPoolExecutor(max_workers=1)
        self.images = {}
        self.frame = self.selected = self.rendered = None
        self.pending = self.dialog = self.prompt = self.closing = None
        self.closed = self.disconnected = False
        self.discard = None
        self.cancelled = Event()
        tr = ui.tr
        bar = ui.box(spacing=6)
        self.add = ui.button(tr("Add image", "添加图片"), self.choose, "list-add", style="primary")
        self.pdf = ui.button(tr("Export PDF", "导出 PDF"), lambda: self.export("pdf"))
        self.png = ui.button(tr("Page as PNG", "单页 PNG"), lambda: self.export("png"))
        for button in (self.add, self.pdf, self.png):
            bar.append(button)
        page.append(bar)
        self.picture = ui.gtk.Picture(can_shrink=True, vexpand=True, height_request=230)
        page.append(self.picture)
        row = ui.box(spacing=6)
        self.previous = ui.button(tr("Previous page", "上一页"), lambda: self.select(-1), "go-previous", only=True)
        self.next = ui.button(tr("Next page", "下一页"), lambda: self.select(1), "go-next", only=True)
        self.counter = ui.label("", hexpand=True)
        self.earlier = ui.button(tr("Move earlier", "前移一页"), lambda: self.edit(-1), "go-up", only=True)
        self.later = ui.button(tr("Move later", "后移一页"), lambda: self.edit(1), "go-down", only=True)
        self.remove = ui.button(tr("Remove page", "移除此页"), lambda: self.edit(0), "edit-delete", only=True)
        for widget in (self.previous, self.counter, self.next, self.earlier, self.later, self.remove):
            row.append(widget)
        page.append(row)
        self.status = ui.label("", "small", True)
        page.append(self.status)
        page.connect("map", self.show)
        page.connect("unmap", self.hide)
        tool.dialog.connect("close-request", lambda dialog: self.defer_close(dialog.close))
        tool.dialog.connect("unrealize", self.shutdown)
        self.refresh()
        if page.get_mapped():
            self.show()

    def active(self):
        return (not self.closed and not self.closing and not self.tool.jobs.closed
                and self.tool.index == self.tool.optional["scanner"] and self.page.get_mapped())

    def show(self, *_):
        if self.frame is None and not self.disconnected and not self.pending and self.active():
            self.submit(lambda: self.pipe.request(None, "read"), self.apply)

    def hide(self, *_):
        self.cancelled.set()
        if self.dialog:
            self.dialog.close()

    def refresh(self):
        tr = self.ui.tr
        ids = [p["id"] for p in self.frame["pages"]] if self.frame else []
        index = ids.index(self.selected) if ids else -1
        ready = not self.pending and not self.dialog and not self.prompt and not self.closing
        edit = ready and self.frame is not None and not self.disconnected
        self.add.set_sensitive(edit)
        for control in (self.remove, self.png, self.pdf):
            control.set_sensitive(edit and bool(ids))
        self.previous.set_sensitive(ready and index > 0)
        self.next.set_sensitive(ready and index + 1 < len(ids))
        self.earlier.set_sensitive(edit and index > 0)
        self.later.set_sensitive(edit and index + 1 < len(ids))
        self.counter.set_text(f"{index+1} / {len(ids)}" if ids else tr("No pages", "尚无页面"))
        if self.rendered != self.selected:
            self.rendered = self.selected
            texture = None
            if ids:
                gdk = self.ui.gdk
                image = self.images[self.selected]
                thumb = image.copy()
                thumb.thumbnail((900, 560))
                texture = gdk.MemoryTexture.new(*thumb.size, gdk.MemoryFormat.R8G8B8A8,
                                                self.ui.glib.Bytes.new(thumb.tobytes()), 4 * thumb.width)
            self.picture.set_paintable(texture)

    def submit(self, work, done):
        check(not self.pending)
        self.pending = self.worker.submit(work)
        self.refresh()
        self.pending.add_done_callback(lambda f: self.ui.glib.idle_add(self.finish, f, done))

    def finish(self, future, done):
        if self.closed or future is not self.pending:
            return False
        self.pending = None
        tr = self.ui.tr
        message = ""
        try:
            result = future.result()
            if isinstance(result, dict) and "error" in result:
                message = (tr("Document limit reached.", "文稿已达上限。") if result["error"] == "limit"
                           else tr("This action is no longer available.", "该操作已失效。"))
            else:
                message = done(result) or ""
        except Problem as exc:
            message = tr(str(exc), exc.chinese)
        except Exception:
            if not self.cancelled.is_set():
                message = tr("Could not finish. Check the file and its size.", "未能完成，请检查文件和大小。")
        if self.pipe.proc is None:
            self.disconnected = True
            message = tr("Disconnected. Keep this window open to view the pages.",
                         "连接已断开。保留此窗口仍可查看已添加的页面。")
        self.status.set_text(message)
        self.refresh()
        if self.closing and not self.pending:
            close, self.closing = self.closing, None
            self.ui.glib.idle_add(close)
        return False

    def apply(self, frame, image=None):
        ids = [p["id"] for p in frame["pages"]]
        if image is not None:
            self.selected = ids[-1]
            self.images[self.selected] = image
        if self.selected not in ids:
            self.images.pop(self.selected, None)
            self.selected = ids[-1] if ids else None
        self.frame = frame
        self.discard = None

    def ready(self):
        return (self.active() and self.frame and not self.disconnected and not self.pending
                and not self.dialog and not self.prompt)

    def select(self, delta):
        if not self.active() or self.pending or self.dialog or self.prompt or not self.selected:
            return
        ids = [p["id"] for p in self.frame["pages"]]
        index = ids.index(self.selected) + delta
        if 0 <= index < len(ids):
            self.cancelled.set()
            self.selected = ids[index]
            self.refresh()

    def edit(self, delta):
        if self.ready() and self.selected:
            frame, key = self.frame, self.selected
            args = dict(op="move", delta=delta) if delta else dict(op="remove")
            self.cancelled = Event()
            self.submit(lambda: self.pipe.request(frame, pageID=key, **args), self.apply)

    def choose(self):
        if not self.ready():
            return
        self.cancelled = cancel = Event()

        def selected(path):
            if path and self.ready() and not cancel.is_set():
                try:
                    stamp = path.lstat()
                except OSError:
                    self.status.set_text(self.ui.tr("Image unavailable.", "图片不可用。"))
                    return
                frame = self.frame

                def append():
                    image, stride, length = scan_files.read_image(path, lambda: check(not cancel.is_set()), stamp)
                    check(not cancel.is_set())
                    reply = self.pipe.request(frame, "append", width=image.width, height=image.height,
                                              bytesPerRow=stride, inputBytes=length)
                    return reply if "error" in reply else (reply, image)

                self.submit(append, lambda pair: self.apply(*pair))

        choose_local(self, self.ui.tr("Add image", "添加图片"), None, "", selected, lambda: not cancel.is_set())

    def export(self, kind):
        if not self.ready() or not self.selected:
            return
        self.cancelled = cancel = Event()
        frame, key = self.frame, self.selected
        args = {"pageID": key} if kind == "png" else {}
        tr = self.ui.tr

        def current():
            return (not cancel.is_set() and self.active() and self.frame is frame
                    and self.selected == key and not self.prompt)

        def prepared(reply):
            ticket = reply["export"]

            def selected(path):
                if self.closed:
                    return
                target = None
                if path and current():
                    try:
                        target = scan_files.Target(path, kind)
                    except Exception:
                        pass
                if not target:
                    cancel.set()
                    self.submit(lambda: self.pipe.request(frame, "cancel", requestID=ticket["requestID"]),
                                lambda _: tr("Choose a new local file.", "请选择本地新文件。") if path else "")
                    return
                images = self.images.copy()

                def write():
                    claimed = False

                    def verify():
                        check(not cancel.is_set())

                    def claim():
                        nonlocal claimed
                        verify()
                        response = self.pipe.request(frame, "claim", requestID=ticket["requestID"])
                        claimed = True
                        check(response.get("export") == ticket)

                    try:
                        data = scan_files.encode(frame["pages"], images, ticket, verify)
                        target.save(data, verify, claim)
                    finally:
                        if not claimed and self.pipe.proc:
                            self.pipe.request(frame, "cancel", requestID=ticket["requestID"])

                self.status.set_text(tr("Saving…", "正在保存…"))
                self.submit(write, lambda _: tr("Saved.", "已保存。"))

            if current():
                title = tr("Export PDF", "导出 PDF") if kind == "pdf" else tr("Export page", "导出当前页")
                try:
                    choose_local(self, title, "." + kind, "Floe", selected, current)
                except Exception:
                    selected(None)
                    raise
            else:
                selected(None)

        self.status.set_text(tr("Preparing…", "正在准备…"))
        self.submit(lambda: self.pipe.request(frame, "prepare", format=kind, **args), prepared)

    def defer_close(self, close):
        if self.closed:
            return False
        if self.prompt or self.dialog:
            (self.prompt or self.dialog).present()
            return True
        if self.pending:
            self.cancelled.set()
            self.closing = close
            return True
        if not self.images or self.discard is self.frame:
            return False
        ui, tr = self.ui, self.ui.tr
        prompt, body = self.tool.window.modal(tr("Discard pages?", "放弃文稿？"), self.tool.dialog,
                                              width=420, height=240)
        self.prompt = prompt
        frame = self.frame
        body.append(ui.label(tr("Closing will discard these pages. Exported files will stay on disk.",
                                "关闭会丢弃这些页面。已导出的文件会保留。"), wrap=True))

        def dismiss(*_):
            if self.prompt is prompt:
                self.prompt = None
                self.refresh()

        def review():
            if self.prompt is prompt:
                prompt.close()
                self.tool.selector.set_selected(self.tool.optional["scanner"])

        def discard():
            if self.prompt is prompt and self.frame is frame:
                self.discard = frame
                prompt.close()
                close()

        prompt.connect("unrealize", dismiss)
        keep = ui.button(tr("Review pages", "查看文稿"), review, style="primary")
        body.append(keep)
        body.append(ui.button(tr("Cancel", "取消"), prompt.close))
        body.append(ui.button(tr("Discard and close", "放弃并关闭"), discard))
        keep.grab_focus()
        return True

    def shutdown(self, *_):
        if not self.closed:
            self.closed = True
            self.cancelled.set()
            self.worker.submit(self.pipe.close)
            self.worker.shutdown(wait=False)
            self.images.clear()
