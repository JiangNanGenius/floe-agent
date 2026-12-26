# SPDX-License-Identifier: MPL-2.0
"""Native, task-scoped HTTPS reader. Nothing runs in the GTK process except plain text display."""

import json
import os
import re
from pathlib import Path
import stat
from urllib.parse import urlsplit
import subprocess
import sys
import time
from threading import Event

import host
from history_panel import ScrollRestore
import local_reading
import public_page
import task_inspector as panel
from store import Store, check, uid
from workbench import draft

MESSAGES = {
    "address": ("Enter a public HTTPS address.", "请输入公开的 HTTPS 网址。"),
    "network": ("Cannot connect. Try again.", "无法连接，请重试。"),
    "redirect": ("Too many redirects.", "重定向次数过多。"),
    "status": ("Page unavailable.", "页面暂不可用。"),
    "format": ("Only static text and HTML are supported.", "仅支持静态文本和 HTML。"),
    "large": ("Page exceeds 1 MiB.", "页面超过 1 MiB。"),
    "empty": ("No readable text.", "没有可阅读的正文。"),
    "timeout": ("Loading timed out. Try again.", "加载超时，请重试。"),
}


def read_page(address, stop):
    try:
        value = public_page.url(address)
    except (ValueError, public_page.Failure):
        return dict(error="address")
    if stop.is_set():
        return None
    command = [sys.executable, "-I", "-B", str(Path(public_page.__file__).resolve())]
    with subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env={},
        cwd="/",
        close_fds=True,
    ) as child:
        deadline = time.monotonic() + 15
        try:
            data = value.encode()
            while not stop.is_set():
                if time.monotonic() >= deadline:
                    return dict(error="timeout")
                try:
                    output, _ = child.communicate(data, timeout=0.15)
                    if child.returncode or len(output) > 1048576:
                        return dict(error="network")
                    return json.loads(output)
                except subprocess.TimeoutExpired:
                    data = None
        finally:
            if child.poll() is None:
                child.kill()
    return None


def identity(root):
    st = os.stat(root / host.LOCAL, follow_symlinks=False)
    check(stat.S_ISSOCK(st.st_mode) and st.st_uid == os.geteuid())
    return st.st_dev, st.st_ino, st.st_ctime_ns


def access(store, db, key):
    if isinstance(key, panel.Home):
        if key.project is not None:
            from desktop_ops import binding
            binding(store, db, key.project)
        return None
    row = panel.current(store, db, key)
    check("webOrigin" not in row and not row.get("nextTask"), "notShared")
    return row


def session(root, key):
    try:
        store = Store(root)
        with store.tx(timeout=0.025) as db:
            access(store, db, key)
            return identity(root)
    except panel.ERRORS:
        return None


def quoted(draft_text, chosen, address, source):
    chosen = chosen.strip()
    check(0 < len(chosen) <= 8000 and local_reading.visible(chosen))
    url = public_page.url(address).split("?", 1)[0]
    return (
        draft_text
        + ("\n\n" if draft_text else "")
        + "\n".join("> " + line for line in chosen.splitlines())
        + "\n"
        + source
        + " · "
        + url
    )


def append(root, key, service, saved, result):
    from desktop_ops import binding
    from unsent_drafts import validate

    store = Store(root)
    with store.tx(timeout=0.05) as db:
        check(identity(root) == service)
        row = access(store, db, key)
        if isinstance(key, panel.Home):
            live = draft(store, key.project, None, db=db)
            check(saved["project"] == key.project and saved["revision"] == live["revision"]
                  and saved["content"] == live["content"] and saved["files"] == live["files"]
                  and saved["legacy"] == live["legacy"], "conflict")
            validate(binding(store, db, key.project) if key.project else None, saved)
            project, task = key.project, None
        else:
            info = local_reading.details(store, db, row)
            check(info["follow"] and not info.get("goal") and not info.get("archived"))
            project, task = key[:2]
            if project:
                live = draft(store, project, task, db=db)
                # An empty, never-saved slot has no durable operation ID yet.
                if live["revision"] is None:
                    live["operationID"] = saved["operationID"]
                check(live == saved and saved["run"] == row["run"], "conflict")
                if saved["files"]:
                    check(info.get("canAttach"), "notShared")
                    grant = binding(store, db, project)
                    for item in saved["files"]:
                        local_reading.excluded(db, grant, item["path"])
                    validate(grant, saved)
            else:
                check(not saved.get("files"), "notShared")
        check(len(result.encode()) <= 16384 and result.startswith(saved["content"]))
        if project and task:
            updated = local_reading.append_change(saved, result)
        else:
            updated = dict(saved, content=result, operationID=uid(), anchor=len(result), cursor=len(result))
        return draft(store, project, task, updated, db=db)


def matches(text, query):
    if not query or len(query) > 256:
        return []
    return [m.span() for m in re.finditer(re.escape(query), text, re.IGNORECASE)]


class Browser:
    def __init__(self, inspector, service):
        self.i, self.w, self.ui = inspector, inspector.w, inspector.ui
        self.key, self.service = inspector.bound, service
        self.pending = None
        self.pages = []
        self.index = -1
        self.detached = False
        ui = self.ui
        tr, gtk = ui.tr, ui.gtk
        self.page = ui.margins(ui.box(True, 9), 12)
        bar = ui.box(spacing=2)
        self.page.append(bar)

        def icon(title, fn, image):
            b = ui.button(title, fn, image, only=True)
            bar.append(b)
            return b

        self.back = icon(tr("Back", "后退"), lambda: self.step(-1), "go-previous")
        self.next = icon(tr("Forward", "前进"), lambda: self.step(1), "go-next")
        self.reload = icon(tr("Reload", "重新加载"), self.retry, "view-refresh")
        self.magnifier = icon(tr("Find on page", "在网页中查找"), self.find, "edit-find")
        bar.append(ui.box(hexpand=True))
        self.expanded = False
        self.expand = icon(tr("Expand or Shrink Browser", "展开或收起浏览器"), self.toggle, "view-fullscreen")
        self.expand.set_focus_on_click(False)
        self.hide = icon(tr("Hide Inspector", "隐藏检查器"), self.dismiss, "window-close")
        self.w.task_files.keep_selection(self.page)
        row = ui.box(spacing=3)
        self.entry = gtk.Entry(placeholder_text="https://", hexpand=True, max_length=4097)
        self.entry.set_width_chars(6)
        self.entry.update_property([gtk.AccessibleProperty.LABEL], [tr("Web address", "网址")])
        self.entry.connect("changed", self.edited)
        self.entry.connect("activate", lambda *_: self.start(self.entry.get_text()))
        row.append(self.entry)
        row.append(ui.button(tr("Go", "前往"), lambda: self.start(self.entry.get_text()), "go-next", only=True))
        self.page.append(row)
        self.findbar = ui.box(spacing=2)
        self.query = gtk.Entry(hexpand=True, max_length=256, placeholder_text=tr("Find", "查找"))
        self.query.set_width_chars(3)
        self.query.update_property([gtk.AccessibleProperty.LABEL], [tr("Find on page", "在网页中查找")])
        self.count = ui.label("", "small")
        self.prev_match = ui.button(tr("Previous match", "上一处"), lambda: self.move(-1), "go-up", only=True)
        self.next_match = ui.button(tr("Next match", "下一处"), lambda: self.move(1), "go-down", only=True)
        close = ui.button(tr("Close find", "关闭查找"), self.end_find, "window-close", only=True)
        for widget in (self.query, self.count, self.prev_match, self.next_match, close):
            self.findbar.append(widget)
        self.findbar.set_visible(False)
        self.page.append(self.findbar)
        self.hits, self.match = [], -1
        self.query.connect("changed", self.search)
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.keypress)
        self.findbar.add_controller(keys)
        self.note = ui.label(tr("Public HTTPS pages · Text only", "公开 HTTPS 网页 · 仅文本"), "small", True)
        self.page.append(self.note)
        self.view = gtk.TextView(editable=False, wrap_mode=gtk.WrapMode.WORD_CHAR, cursor_visible=True)
        self.body = self.view.get_buffer()
        self.scroll = ui.scroll(self.view)
        self.page.append(self.scroll)
        self.restore = ScrollRestore(ui, self.scroll)
        self.links = gtk.DropDown()
        self.links.set_tooltip_text(tr("Page links", "网页链接"))
        self.links.set_hexpand(True)
        self.linkbar = ui.box(spacing=3)
        self.linkbar.append(self.links)
        self.linkbar.append(ui.button(tr("Open link", "打开链接"), self.follow, "go-next", only=True))
        self.links.update_property([gtk.AccessibleProperty.LABEL], [tr("Page links", "网页链接")])
        self.page.append(self.linkbar)
        self.quote = ui.button(tr("Quote selection", "引用选文"), self.insert, "insert-text")
        self.quote.set_focus_on_click(False)
        self.page.append(self.quote)
        self.body.connect("notify::has-selection", lambda *_: self.enable())
        self.linkbar.set_visible(False)
        self.end_find(False)
        self.enable()

    def layout(self, compact):
        # The host measures the workspace after subtracting the sidebar.
        # A full-detail page already has one Back action in the main header.
        self.expand.set_visible(not compact)
        self.hide.set_visible(not compact and not self.expanded)
        image = self.expand.get_child().get_first_child()
        image.set_from_icon_name("view-restore-symbolic" if self.expanded else "view-fullscreen-symbolic")

    def toggle(self):
        if (self.expand.get_mapped() and self.i.allowed() and self.active()
                and self.w.pages.get_width() >= 760):
            self.expanded = not self.expanded
            self.w.layout_key = None

    def dismiss(self):
        if self.i.browser is self and self.i.allowed() and self.active():
            self.w.hide_inspector()

    def find(self):
        if self.magnifier.get_sensitive() and self.active():
            self.findbar.set_visible(True)
            self.query.grab_focus()
            self.query.select_region(0, -1)

    def keypress(self, _, key, code, mods):
        gdk = self.ui.gdk
        if key == gdk.KEY_Escape:
            self.end_find()
            return True
        focus = self.w.win.get_focus()
        if key in (gdk.KEY_Return, gdk.KEY_KP_Enter) and focus and focus.is_ancestor(self.query):
            self.move(-1 if mods & gdk.ModifierType.SHIFT_MASK else 1)
            return True
        return False

    def end_find(self, focus=True):
        self.findbar.set_visible(False)
        self.query.set_text("")
        self.hits, self.match = [], -1
        self.count.set_text("")
        self.prev_match.set_sensitive(False)
        self.next_match.set_sensitive(False)
        if focus:
            self.view.grab_focus()

    def search(self, *_):
        if not self.findbar.get_visible() or self.index < 0 or self.detached:
            return
        self.hits = matches(self.pages[self.index]["body"], self.query.get_text())
        self.match = -1
        self.prev_match.set_sensitive(len(self.hits) > 1)
        self.next_match.set_sensitive(len(self.hits) > 1)
        if self.hits:
            self.move(1)
        else:
            self.body.place_cursor(self.body.get_iter_at_mark(self.body.get_insert()))
            self.count.set_text("0/0" if self.query.get_text() else "")

    def move(self, step):
        if not self.hits or self.i.browser is not self or self.key != panel.route(self.w):
            return
        self.restore.cancel()
        self.match = (self.match + step) % len(self.hits)
        start, end = self.hits[self.match]
        self.count.set_text(f"{self.match + 1}/{len(self.hits)}")
        self.body.select_range(self.body.get_iter_at_offset(start), self.body.get_iter_at_offset(end))
        self.view.scroll_to_mark(self.body.get_insert(), 0.05, True, 0, 0.35)

    def remember(self):
        if not self.detached and self.index >= 0 and not self.restore.pending:
            self.pages[self.index]["position"] = self.scroll.get_vadjustment().get_value()
        self.restore.cancel()
        self.end_find(False)
        self.i.link_request = None

    def edited(self, *_):
        self.i.link_request = None
        if self.pending:
            self.cancel()
            self.note.set_visible(False)
        self.enable()

    def enable(self):
        self.magnifier.set_sensitive(self.index >= 0 and not self.detached)
        self.back.set_sensitive(self.index > 0 or (self.detached and self.index == 0))
        self.next.set_sensitive(not self.detached and 0 <= self.index < len(self.pages) - 1)
        self.reload.set_sensitive(bool(not self.pending and (self.index >= 0 or self.entry.get_text())))
        self.quote.set_sensitive(
            bool(
                self.index >= 0
                and self.entry.get_text() == self.pages[self.index]["address"]
                and not self.pending
                and self.body.get_has_selection()
                and self.w.edit
                and self.w.input.get_editable()
                and (isinstance(self.key, panel.Home)
                     or (self.w.snapshot and self.w.snapshot.get("follow") and not self.w.snapshot.get("goal")))
            )
        )

    def cancel(self):
        if self.pending:
            self.pending.set()
        self.pending = None

    def close(self):
        self.cancel()
        self.restore.cancel()
        self.end_find(False)
        self.pages.clear()
        self.index = -1
        self.entry.set_text("")
        self.body.set_text("")
        self.links.set_model(None)
        self.service = None

    def active(self):
        if self.i.browser is not self or self.key != panel.route(self.w):
            return False
        if not self.service or self.service != session(self.w.root, self.key):
            self.w.close_inspector()
            return False
        return True

    def display(self):
        self.detached = False
        page = self.pages[self.index]
        self.entry.set_text(page["address"])
        self.body.set_text(page["body"])
        self.body.place_cursor(self.body.get_start_iter())
        self.scroll.get_vadjustment().set_value(0)
        tr = self.ui.tr
        self.note.set_text(tr("Showing part of the page", "仅显示部分正文") if page["partial"] else "")
        self.note.set_visible(page["partial"])
        links = page["links"]
        self.links.set_model(
            self.ui.gtk.StringList.new(
                [(urlsplit(url).hostname + " · " + caption)[:32] for url, caption in links]
            )
        )
        self.linkbar.set_visible(bool(links))
        if page.get("position"):
            self.restore.schedule(
                self.scroll,
                lambda: self.i.browser is self and not self.detached and self.pages[self.index] is page,
                page["position"],
            )
        self.enable()

    def step(self, amount):
        if self.detached and amount < 0:
            amount = 0
        if not self.active() or not 0 <= self.index + amount < len(self.pages):
            return
        self.cancel()
        self.remember()
        self.index += amount
        self.display()

    def retry(self):
        if self.pending:
            return
        self.start(self.entry.get_text())

    def follow(self):
        if self.index < 0 or self.pending:
            return
        links = self.pages[self.index]["links"]
        pos = self.links.get_selected()
        if 0 <= pos < len(links):
            self.start(links[pos][0])

    def start(self, value):
        if not self.active() or not self.i.allowed():
            return
        self.cancel()
        self.remember()
        self.detached = True
        self.entry.set_text(value)
        token = self.pending = Event()
        self.note.set_visible(True)
        self.note.set_text(self.ui.tr("Loading…", "正在读取…"))
        self.linkbar.set_visible(False)
        self.body.set_text("")
        self.enable()

        def finish(page):
            if token.is_set() or token is not self.pending or not self.active():
                return
            self.pending = None
            if not page or "error" in page:
                error = page.get("error") if page else "network"
                self.note.set_text(self.ui.tr(*MESSAGES.get(error, MESSAGES["network"])))
                self.enable()
                return
            if self.index >= 0 and self.pages[self.index]["address"] == page["address"]:
                self.pages[self.index] = page
            else:
                self.pages = (self.pages[: self.index + 1] + [page])[-12:]
                self.index = len(self.pages) - 1
            self.display()

        def load():
            if token.is_set() or session(self.w.root, self.key) != self.service:
                return None
            return read_page(value, token)

        self.w.async_call(load, finish)

    def insert(self):
        w = self.w
        if not self.active() or not self.i.allowed() or not self.quote.is_sensitive() or self.pending:
            return
        span = self.body.get_selection_bounds()
        if not span or self.index < 0 or not w.edit or not w.input.get_editable():
            return
        page = self.pages[self.index]
        self.note.set_visible(True)
        try:
            chosen = self.body.get_text(*span, False)
            result = quoted(w.contents(), chosen, page["address"], self.ui.tr("Source", "来源"))
            if len(result.encode()) > 16384:
                self.note.set_text(self.ui.tr("Draft too long. Select less text.", "草稿过长，请缩短选文。"))
                return
            if not w.flush(timeout=0.05):
                self.note.set_text(self.ui.tr("Draft changed. Check your draft.", "草稿已更改，请重新核对。"))
                return
            row = append(w.root, self.key, self.service, w.edit, result)
        except panel.ERRORS:
            self.note.set_text(
                self.ui.tr("Not inserted. Check the selection and draft.", "未插入，请核对选文和草稿。")
            )
            return
        suffix = row["content"][len(w.edit["content"]):]
        w.edit = w.saved_selection = None
        if w.project and w.task:
            # Avoid releasing the X11 selection while closing the reading pane.
            w.buf.insert(w.buf.get_end_iter(), suffix)
            w.buf.select_range(w.buf.get_iter_at_offset(row["cursor"]), w.buf.get_iter_at_offset(row["anchor"]))
        else:
            w.buf.set_text(row["content"])
            w.buf.place_cursor(w.buf.get_end_iter())
        w.edit, w.persisted_operation = row, row["operationID"]
        w.close_inspector()
        w.enable()
        if w.input.get_mapped():
            w.input.grab_focus()
        else:
            # In compact layout the editor returns at the next allocation.
            def focus(*_):
                if (
                    panel.route(w) == self.key
                    and not w.inspector_open
                    and w.edit is row
                    and w.input.get_mapped()
                    and self.i.allowed()
                ):
                    w.input.grab_focus()
                return False

            w.input.add_tick_callback(focus)
