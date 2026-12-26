# SPDX-License-Identifier: MPL-2.0
"""GTK4 Creative. Import from the desktop action only, as for toolbox_panel."""

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from pathlib import Path
from threading import Event

import creative_store as store


MESSAGES = {
    "changed": ("Canvas changed. Reopen it.", "画布已变更，请重新打开"),
    "large": ("This file or canvas is too large.", "文件或画布过大"),
    "text": ("Check the text and its length.", "请检查文字内容和长度"),
    "local": ("Choose a local file without links.", "请选择本地非链接文件"),
    "fit": ("Shorten the text to fit the frame.", "文字放不下，请缩短内容"),
    "font": ("Install a supported desktop font.", "请安装可用的桌面字体"),
    "image": ("Choose a valid still PNG or JPEG.", "请选择有效的 PNG 或 JPEG 静态图片"),
    "unsupported": ("Only simple, unlocked single pages with text or pictures can be imported.",
                    "仅支持未锁定的单页文字和图片，请在原应用中打开此画布"),
    "hash": ("Canvas verification failed.", "画布校验失败"),
    "extension": ("Keep the suggested extension.", "请保留建议的文件扩展名"),
    "invalid": ("Could not read this canvas.", "无法读取此画布"),
}


class Creative:
    def __init__(self, window, ui, *, embedded=False, on_close=None):
        self.window, self.ui, self.t = window, ui, ui.tr
        self.cancelled = Event()
        self.library = store.Library(window.root / "creative", self.cancelled)
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="creative")
        self.generation = 0
        self.pending = self.current = self.drag = None
        self.closed = False
        self.trash = False
        self.offset = 0
        self.list_origin = self.list_scroll = None
        self.filter = None
        self.query = ""
        self.embedded, self.on_close = embedded, on_close
        self.child = self.deferred = None
        self.hidden = False
        self.layout = layout = ui.margins(ui.box(True, 8), 14)
        self.body = ui.box(True, 8, vexpand=True)
        self.status = ui.label("", "small", True)
        layout.append(self.body)
        layout.append(self.status)
        if embedded:
            self.dialog = window.win
            layout.connect("unmap", self.hide)
            layout.connect("map", self.reveal)
        else:
            self.dialog, _ = window.modal(
                self.t("Creative", "创意"), panel=layout,
                width=min(920, max(320, window.win.get_width()-28)),
                height=min(720, max(360, window.win.get_height()-24)))
            self.dialog.connect("close-request", self.close)
            self.dialog.connect("unrealize", self.close)
        self.show_list()

    def hide(self, *_):
        self.hidden = True
        self.drag = None
        self.cancelled.set()
        if self.child:
            self.child.set_visible(False)

    def reveal(self, *_):
        if self.closed:
            return
        self.hidden = False
        if not self.pending:
            self.cancelled.clear()
        if self.deferred:
            callback, self.deferred = self.deferred, None
            callback()
        if self.child:
            self.child.present()
        elif self.filter is not None:
            # Search may have been cancelled when the page was hidden.
            self.changed(self.filter)

    def popup(self, title, panel, width, height):
        child, _ = self.window.modal(title, self.dialog, panel=panel, width=width, height=height)
        self.child = child

        def forget(*_):
            if self.child is child:
                self.child = None
            return False
        child.connect("close-request", forget)
        child.connect("unrealize", forget)
        return child

    def leave(self):
        if not self.closed:
            self.close()
            if self.on_close:
                self.on_close()

    def close(self, *_):
        if self.closed:
            return False
        self.closed = True
        self.list_origin = self.list_scroll = None
        self.deferred = None
        if self.child:
            self.child.close()

        self.cancelled.set()
        self.generation += 1
        self.current = self.drag = None
        self.worker.shutdown(wait=False, cancel_futures=True)
        return False

    def fail(self, error):
        if isinstance(error, FileExistsError):
            msg = ("Choose a new filename.", "文件已存在，请换一个文件名")
        elif isinstance(error, ImportError):
            msg = ("Install python3-pil.",
                   "请安装 python3-pil")
        elif isinstance(error, store.Problem):
            msg = MESSAGES.get(str(error), MESSAGES["invalid"])
        elif isinstance(error, (ValueError, KeyError, TypeError, store.zipfile.BadZipFile)):
            msg = MESSAGES["invalid"]
        else:
            msg = ("Could not finish. Check the file and storage.", "操作未完成，请检查文件及存储空间")
        self.status.set_text(self.t(*msg))

    def run(self, work, done, *, search=False):
        if self.closed or self.hidden or self.pending is not None:
            return
        controls = self.search_controls if search else (self.body,)
        for widget in controls:
            widget.set_sensitive(False)
        self.status.set_text(self.t("Working…", "处理中…"))
        self.generation += 1
        stamp = self.generation
        job = self.pending = self.worker.submit(work)

        def poll():
            if self.closed or self.generation != stamp or job is not self.pending:
                return False
            if not job.done():
                return True
            self.pending = None
            interrupted = self.cancelled.is_set()

            def apply():
                if self.closed or stamp != self.generation:
                    return
                self.cancelled.clear()
                for widget in controls:
                    widget.set_sensitive(True)
                self.status.set_text("")
                try:
                    result = job.result()
                    if interrupted and isinstance(result, store.BasicCopy):
                        return
                    done(result)
                except Exception as error:
                    if not interrupted or str(error) != "cancelled":
                        self.fail(error)
                    elif search and self.filter is not None:
                        # Resumed before a cancelled catalog read finished.
                        self.changed(self.filter)
            if self.hidden:
                self.deferred = apply
            else:
                apply()
            return False
        self.ui.glib.timeout_add(45, poll)

    def changed(self, entry):
        if entry is self.filter and entry.get_text() != self.query:
            self.show_list(entry=entry)

    def list_header(self, trash):
        ui, t = self.ui, self.t
        ui.clear(self.body)
        bar = ui.box(spacing=6)
        self.body.append(bar)
        self.filter = self.search_controls = None
        self.results = ui.box(True, 8, vexpand=True)
        if trash:
            bar.append(ui.button(t("Canvases", "画布"), self.show_list, "go-previous"))
            bar.append(ui.label(t("Trash", "废纸篓"), "title"))
        else:
            self.filter = ui.gtk.SearchEntry(placeholder_text=t("Find canvases", "查找画布"), hexpand=True)
            self.filter.set_text(self.query)
            self.filter.connect("search-changed", self.changed)
            self.filter.connect("stop-search", lambda entry: entry.set_text(""))
            bar.append(self.filter)
            actions = ui.box(spacing=6)
            bar.append(actions)
            actions.append(ui.button(t("Import canvas…", "导入画布…"), lambda: self.pick("import"), "document-open"))
            actions.append(ui.button(t("Trash", "废纸篓"), lambda: self.show_list(True), "user-trash", only=True))
            self.body.append(ui.label(t("Quick start", "快速开始"), "section"))
            create = ui.button(t("New canvas", "新建画布"), self.create, "document-new")
            self.body.append(create)
            self.search_controls = (actions, create, self.results)
            self.body.append(ui.label(t("Canvases", "画布"), "section"))
        self.body.append(self.results)

    def show_list(self, trash=False, offset=0, *, entry=None):
        query = entry.get_text() if entry is not None else self.query
        entering_trash = self.list_bookmark() if trash and not self.trash else None
        origin = self.list_origin if (self.current or self.trash) and not trash else None
        if origin:
            mark, offset, position = origin
            query = mark[0]

        def show(rows):
            ui, t = self.ui, self.t
            if entry is not None:
                if entry is not self.filter:
                    return
                if query != entry.get_text():
                    # Coalesce edits while the single catalog reader was busy.
                    self.changed(entry)
                    return
                self.query = query
                ui.clear(self.results)
            else:
                if origin:
                    if offset and not rows:
                        # A rename or another window can remove the last page.
                        self.list_origin = mark, 0, 0
                        self.show_list()
                        return
                    self.query = query
                self.list_header(trash)
                # Paging and restoring inside Trash must not overwrite the source list.
                if not (trash and self.trash):
                    self.list_origin = entering_trash
                if origin:
                    self.filter.get_delegate().select_region(mark[1], mark[2])
            self.current = self.drag = None
            self.trash, self.offset = trash, offset
            column = ui.box(True, 4)
            self.list_scroll = view = ui.scroll(column)
            self.results.append(view)
            if origin and position:
                def active():
                    return not self.closed and not self.hidden and self.list_scroll is view
                ui.history_panel.ScrollRestore(ui, view).schedule(view, active, position)
            if not rows:
                column.append(ui.margins(ui.label(t("No canvases", "暂无画布"), "small"), 14))
            for key, title, version, modified in rows[:24]:
                row = ui.box(spacing=4)
                column.append(row)
                if trash:
                    row.append(ui.label(title, hexpand=True))
                else:
                    btn = ui.button(title, lambda k=key: self.open(k), "image-x-generic")
                    import time
                    try:
                        when = time.strftime("%Y-%m-%d  %H:%M",time.localtime(modified))
                    except (ValueError, TypeError, OverflowError, OSError):
                        when = ""
                    btn.get_child().append(ui.label(when,"small"))
                    btn.set_hexpand(True)
                    row.append(btn)

                def toggle(k=key, v=version):
                    self.run(lambda: self.library.trash(k, v, not trash),
                             lambda _: self.show_list(trash, max(0, offset-24) if len(rows)==1 else offset))

                row.append(ui.button(t("Restore", "恢复") if trash else t("Move to Trash", "移入废纸篓"),
                                     toggle, "edit-undo" if trash else "user-trash", only=not trash))
            if offset or len(rows) > 24:
                pages = ui.box(spacing=6)
                self.results.append(pages)
                if offset:
                    pages.append(ui.button(t("Previous", "上一页"), lambda: self.show_list(trash, offset-24)))
                if len(rows) > 24:
                    pages.append(ui.button(t("Next", "下一页"), lambda: self.show_list(trash, offset+24)))
        self.run(lambda: self.library.catalog(trash, offset, "" if trash else query), show,
                 search=entry is not None)

    def ask(self, title, value, complete, multiline=False):
        ui, t = self.ui, self.t
        gtk = ui.gtk
        panel = ui.margins(ui.box(True, 10), 14)
        if multiline:
            field = gtk.TextView(wrap_mode=gtk.WrapMode.WORD_CHAR)
            field.get_buffer().set_text(value)
            panel.append(ui.scroll(field))
        else:
            field = gtk.Entry(text=value, hexpand=True)
            panel.append(field)
        field.update_property([gtk.AccessibleProperty.LABEL], [title])
        hint = ui.label("", "small", True)
        panel.append(hint)
        stamp = self.generation

        def accept(*_):
            if self.closed or self.hidden or stamp != self.generation:
                return
            if multiline:
                buf = field.get_buffer()
                if buf.get_char_count() > 2048:
                    hint.set_text(t("Limit 2,048 characters", "最多输入 2048 个字符"))
                    return
                value = buf.get_text(*buf.get_bounds(), True)
            else:
                value = field.get_text().strip()
            try:
                store.clean(value, 2048 if multiline else 96, multiline)
            except ValueError:
                if multiline:
                    hint.set_text(t(*MESSAGES["text"]))
                else:
                    hint.set_text(name_error)
                    field.grab_focus()
                return
            dialog.close()
            complete(value)
        if not multiline:
            name_error = t("Enter a valid name of up to 96 characters.", "请输入有效的画布名称，最多 96 个字符。")

            def clear_name_error(entry):
                if hint.get_text() != name_error:
                    return
                try:
                    store.clean(entry.get_text().strip())
                except ValueError:
                    return
                hint.set_text("")

            field.connect("changed", clear_name_error)
            field.connect("activate", accept)
        panel.append(ui.button(t("Save", "保存"), accept, style="primary"))
        dialog = self.popup(title, panel, width=390, height=240 if multiline else 150)
        field.grab_focus()

    def create(self):
        def save(name):
            self.run(lambda: self.library.commit(*store.blank(name), 0), self.edit)
        self.ask(self.t("New canvas", "新建画布"), "", save)

    def list_bookmark(self):
        # Record only this window's list position. Always reload the catalog on return.
        mark = self.window.library.bookmark(self.filter)
        if not mark:
            return
        offset = self.offset if mark[0] == self.query else 0
        position = self.list_scroll.get_vadjustment().get_value() if mark[0] == self.query else 0
        return mark, offset, position

    def open(self, key):
        origin = self.list_bookmark()
        if not origin:
            return

        def loaded(result):
            self.edit(result)
            self.list_origin = origin

        def load():
            board, files, version = self.library.load(key)
            return board, files, version, None, store.render(board, files)
        self.run(load, loaded)

    def change(self, mutate):
        board, files, version, key = self.current
        def update():
            copy, assets = deepcopy(board), files.copy()
            selected = mutate(copy, assets, key)
            return self.library.commit(copy, assets, version, selected)
        self.run(update, self.edit)

    def rename(self):
        def save(title):
            def update(board, files, key):
                board["name"] = title
                return key
            self.change(update)
        self.ask(self.t("Rename", "重命名"), self.current[0]["name"], save)

    def add_text(self):
        self.ask(self.t("Add text", "添加文字"), "",
                 lambda text: self.change(lambda board, files, _: store.add(board, files, text=text)), True)

    def revise(self):
        node = self.selected()
        if not node or node["kind"] != "text":
            return

        def save(text):
            def update(board, files, key):
                next(n for n in board["documents"][0]["nodes"] if n["id"] == key)["text"] = text
                return key
            self.change(update)
        self.ask(self.t("Edit text", "编辑文字"), node["text"], save, True)

    def pick(self, mode):
        ui, t = self.ui, self.t
        gtk = ui.gtk
        writing = mode in ("png", "canvas")
        suffix = ".png" if mode == "png" else ".floeCanvas"
        panel = ui.box(True, 6)
        chooser = gtk.FileChooserWidget(action=gtk.FileChooserAction.SAVE if writing
                                        else gtk.FileChooserAction.OPEN, vexpand=True)
        if writing:
            chooser.set_current_name("Floe"+suffix)
        else:
            pattern = gtk.FileFilter()
            patterns = ("png", "jpg", "jpeg") if mode == "image" else ("floeCanvas",)
            for ext in patterns:
                pattern.add_suffix(ext)
            pattern.set_name("PNG / JPEG" if mode == "image" else "Floe Canvas")
            chooser.add_filter(pattern)
        panel.append(chooser)
        hint = ui.label("", wrap=True)
        panel.append(hint)
        stamp = self.generation

        def accept():
            if self.closed or self.hidden or stamp != self.generation:
                return
            file = chooser.get_file()
            path = file.get_path() if file and file.is_native() else None
            if not path:
                hint.set_text(t(*MESSAGES["local"]))
                return
            path = Path(path)
            if writing and path.suffix.lower() != suffix.lower():
                hint.set_text(t(*MESSAGES["extension"]))
                return
            dialog.close()
            if mode == "import":
                def insert():
                    value = store.unpack(store.read_local(path), offer_copy=True)
                    if isinstance(value, store.BasicCopy):
                        return value
                    return self.library.commit(*value, 0)
                self.run(insert, self.imported)
            elif mode == "image":
                self.change(lambda board, files, _: store.add(
                    board, files, raw=store.read_local(path, 12*store.MIB)))
            else:
                board, files = self.current[:2]
                encode = store.render if mode == "png" else store.pack
                self.run(lambda: store.export_new(path, encode(board, files), suffix, self.cancelled),
                         lambda _: self.status.set_text(t("Exported", "已导出")))
        title = t("Export", "导出") if writing else t("Open", "打开")
        panel.append(ui.margins(ui.button(title, accept, style="primary"), 10))
        dialog = self.popup(title, panel, width=700, height=490)

    def imported(self, result):
        if not isinstance(result, store.BasicCopy):
            self.edit(result)
            return
        ui, t = self.ui, self.t
        panel = ui.margins(ui.box(True, 12), 18)
        panel.append(ui.label(result.board["name"], "title"))
        panel.append(ui.label(t(
            "Copy the current text and images only. History and sync stay in the original.",
            "仅复制当前文字和图片。编辑历史和同步设置保留在原件中。"), wrap=True))
        stamp = self.generation

        def approve():
            if self.closed or self.hidden or self.child is not dialog or stamp != self.generation:
                return
            dialog.close()
            self.run(lambda: result.save(self.library), self.edit)

        title = t("Save a basic copy", "另存基础副本")
        panel.append(ui.button(title, approve, style="primary"))
        panel.append(ui.button(t("Cancel", "取消"), lambda: dialog.close()))
        dialog = self.popup(title, panel, 372, 228)

    def selected(self):
        board, _, _, key = self.current
        return next((n for n in board["documents"][0]["nodes"] if n["id"] == key), None)

    def select(self, key):
        board, files, version, old = self.current
        if old != key:
            self.run(lambda: (board, files, version, key, store.render(board, files, key)), self.edit)

    def translate(self, key, x, y):
        def update(board, files, _):
            store.move(board, key, x, y)
            return key
        self.change(update)

    def begin(self, _, x, y):
        if self.closed or self.pending or not self.current:
            return
        board = self.current[0]
        factor, left, top = store.fit((self.picture.get_width(), self.picture.get_height()), store.extent(board))
        key = store.hit(board, (x-left)/factor, (y-top)/factor)
        self.drag = self.generation, key, factor

    def end(self, _, dx, dy):
        event, self.drag = self.drag, None
        if self.closed or not event or event[0] != self.generation:
            return
        _, key, scale = event
        if key and abs(dx)+abs(dy) >= 3:
            self.translate(key, round(dx/scale), round(dy/scale))
        else:
            self.select(key)

    def edit(self, result):
        self.query = ""
        ui, t = self.ui, self.t
        board, files, version, key, png = result
        texture = ui.gdk.Texture.new_from_bytes(ui.glib.Bytes.new(png))
        prior = self.current
        self.current = board, files, version, key
        if not prior or prior[0]["id"] != board["id"]:
            self.filter = self.search_controls = self.results = self.list_scroll = None
            ui.clear(self.body)
            bar = ui.box(spacing=4)
            bar.append(ui.button(t("Canvases", "画布"), self.show_list, "go-previous", only=True))
            self.name = ui.label("", "title", hexpand=True)
            bar.append(self.name)
            bar.append(ui.button(t("Rename", "重命名"), self.rename, "document-edit", only=True))
            bar.append(ui.button(t("Export PNG", "导出 PNG"), lambda: self.pick("png"), "image-x-generic", only=True))
            bar.append(ui.button(t("Export canvas", "导出画布"), lambda: self.pick("canvas"),
                                 "document-save-as", only=True))
            self.body.append(bar)
            self.picture = ui.gtk.Picture(can_shrink=True, vexpand=True, hexpand=True)
            self.picture.set_content_fit(ui.gtk.ContentFit.CONTAIN)
            gesture = ui.gtk.GestureDrag()
            gesture.connect("drag-begin", self.begin)
            gesture.connect("drag-end", self.end)
            self.picture.add_controller(gesture)
            self.body.append(self.picture)
            bar = ui.box(spacing=5)
            bar.append(ui.button(t("Text", "文字"), self.add_text, "list-add"))
            bar.append(ui.button(t("Image", "图片"), lambda: self.pick("image"), "list-add"))
            self.revise_btn = ui.button(t("Edit text", "编辑文字"), self.revise, "document-edit", only=True)
            bar.append(self.revise_btn)
            self.body.append(bar)
            self.tools = ui.box(True, 4)
            self.body.append(self.tools)
        self.picture.set_paintable(texture)
        self.name.set_text(board["name"])
        self.picture.set_alternative_text(board["name"])
        node = self.selected()
        self.revise_btn.set_sensitive(bool(node and node["kind"] == "text"))
        ui.clear(self.tools)
        nodes = board["documents"][0]["nodes"]
        self.tools.set_visible(bool(nodes))
        if nodes:
            labels = [str(i+1)+" · "+(n.get("text") or t("Image", "图片")).replace("\n", " ")[:10]
                      for i, n in enumerate(nodes)]
            selector = ui.gtk.DropDown.new_from_strings(labels)
            selector.set_selected(next((i for i,n in enumerate(nodes) if n["id"] == key), 0xffffffff))
            selector.update_property([ui.gtk.AccessibleProperty.LABEL], [t("Object", "对象")])
            selector.connect("notify::selected", lambda choice, _: self.select(nodes[choice.get_selected()]["id"])
                             if choice.get_selected() < len(nodes) else None)
            selector.set_hexpand(True)
            self.tools.append(selector)
            arrows = ui.box(spacing=4, halign=ui.gtk.Align.CENTER)
            self.tools.append(arrows)
            for title, icon, x, y in ((t("Left", "左移"), "go-previous", -12, 0),
                                      (t("Up", "上移"), "go-up", 0, -12),
                                      (t("Down", "下移"), "go-down", 0, 12),
                                      (t("Right", "右移"), "go-next", 12, 0)):
                btn = ui.button(title, lambda dx=x, dy=y: self.translate(key, dx, dy), icon, only=True)
                btn.set_sensitive(node is not None)
                arrows.append(btn)
        self.status.set_text(t("Saved", "已保存"))
