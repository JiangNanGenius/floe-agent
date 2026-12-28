# SPDX-License-Identifier: MPL-2.0
"""Local, paged reading above the live transcript. Bookmarks contain no message text."""

import sqlite3
from threading import Event

import history_attachment
import local_reading
import message_menu
from store import Reject, Store


def add_turn(w, ui, box, turn, open_turn):
    for field in ("prompt", "answer"):
        if turn[field]:
            value = ui.label(turn[field], "pill" if field == "prompt" else "answer", True, selectable=True)
            box.append(message_menu.regular(w, ui, value, field, turn["id"]))
        if field == "prompt" and turn.get("originals"):
            history_attachment.add(w, ui, box, turn["id"], *turn["originals"])
    if turn["partial"]:
        box.append(ui.button(ui.tr("View full turn", "查看完整轮次"), lambda: open_turn(turn["id"])))


class ScrollRestore:
    """One short-lived frame callback. User input always takes precedence."""

    def __init__(self, ui, *views):
        self.pending = self.on_input = None
        gtk = ui.gtk
        for view in views:
            wheel = gtk.EventControllerScroll.new(gtk.EventControllerScrollFlags.BOTH_AXES)
            press = gtk.GestureClick(button=0)
            keys = gtk.EventControllerKey()
            for controller, signal in ((wheel, "scroll"), (press, "pressed"), (keys, "key-pressed")):
                controller.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
                controller.connect(signal, self.cancel)
                view.add_controller(controller)
            view.connect("unmap", self.unmapped)

    def unmapped(self, view):
        if self.pending and self.pending[0] is view:
            self.cancel()

    def cancel(self, *event):
        if event and self.on_input:
            self.on_input()
        if self.pending:
            view, handle = self.pending
            self.pending = None
            view.remove_tick_callback(handle)
        return False

    def schedule(self, view, active, position=None):
        self.cancel()
        frames = 0

        def tick(widget, _clock):
            nonlocal frames
            frames += 1
            if active():
                adj = widget.get_vadjustment()
                limit = max(0, adj.get_upper() - adj.get_page_size())
                # Ticks precede allocation. Wait for one complete frame and a
                # usable range. A resized/shorter transcript may require clamping.
                if frames == 1:
                    return True
                # Resolve row-relative positions after GTK has allocated the new rows.
                value = position() if callable(position) else position
                if frames < 6 and (not limit or (value is not None and limit < value)):
                    return True
                self.pending = None
                adj.set_value(adj.get_upper() if value is None else min(limit, max(0, value)))
            self.pending = None
            return False

        self.pending = view, view.add_tick_callback(tick)


class Earlier:
    def __init__(self, w, ui):
        self.w, self.ui = w, ui
        self.saved = {}
        self.offsets = {}
        self.origin = None
        self.cancel = Event()
        self.page = 0
        self.result = None
        self.start = ui.button(ui.tr("Load Earlier Messages", "加载更早的消息"), self.open, "go-up")
        self.start.set_visible(False)
        self.layout = ui.box(True, 8, vexpand=True, visible=False)
        bar = ui.box(spacing=4)
        self.older = ui.button(
            ui.tr("Load Earlier Messages", "加载更早的消息"),
            lambda: self.load(self.page + 1),
            "go-previous",
            only=True,
        )
        self.newer = ui.button(
            ui.tr("Load Newer Messages", "加载更新的消息"), self.next_page, "go-next", only=True
        )
        bar.append(self.older)
        bar.append(self.newer)
        bar.append(ui.button(ui.tr("Latest message", "最新消息"), self.latest, "go-down"))
        self.layout.append(bar)
        self.rows = ui.box(True, 12, margin_bottom=16)
        self.scroll = ui.scroll(self.rows)
        self.layout.append(self.scroll)
        self.restore = ScrollRestore(ui, self.scroll, w.feed)

    def key(self):
        w = self.w
        t = w.snapshot
        if (
            w.closed
            or w.page != "task"
            or w.reader.origin
            or not t
            or not w.task
            or t["id"] != w.task
            or t["projectID"] != w.project
        ):
            return None
        recent = tuple(r["id"] for r in t.get("history", []))
        if len(recent) == local_reading.PAGE and recent[0] != t["thread"]:
            return w.project, w.task, t["run"], t["thread"], recent, w.generation

    def remember(self):
        if self.origin is None:
            return False
        if self.page:
            self.saved[self.origin[:2]] = (self.page, self.scroll.get_vadjustment().get_value())
        return True

    def reset(self):
        self.restore.cancel()
        self.cancel.set()
        self.offsets.clear()
        self.origin = None
        self.page = 0
        self.result = None
        self.layout.set_visible(False)
        self.ui.clear(self.rows)

    def sync(self):
        key = self.key()
        self.start.set_visible(bool(key))
        if self.origin and self.origin != key:
            self.reset()
        if key and not self.origin and key[:2] in self.saved:
            self.load(*self.saved[key[:2]])
        self.w.feed.set_visible(bool(self.w.task and not self.w.reader.origin and not self.origin))

    def review(self):
        """Recheck displayed content on a store change without rebuilding stable rows."""
        if not self.result or self.origin != self.key():
            return None
        key, result, page, token = self.origin, self.result, self.page, self.cancel

        def read():
            try:
                if local_reading.history_stamp(Store(self.w.root)) == result[2]:
                    return result
                return local_reading.earlier(self.w.root, *key[:-1], page, lambda: not token.is_set())
            except (OSError, Reject, sqlite3.Error, ValueError, KeyError, TypeError):
                return None

        def finish(updated):
            if not token.is_set() and self.key() == key:
                if not updated or updated[:2] != result[:2]:
                    self.latest(follow=False)
                else:
                    self.result = updated

        return read, finish

    def open(self):
        if self.key() and not self.origin:
            self.w.remember()
            self.load(1)

    def next_page(self):
        if self.page > 1:
            self.load(self.page - 1)
        else:
            self.latest()

    def latest(self, follow=True):
        if not self.origin:
            return
        key = self.key()
        latest = None
        if follow and key == self.origin and self.w.snapshot.get("nextTask"):
            latest = next(
                (
                    row["id"]
                    for row in (self.w.state or {}).get("tasks", [])
                    if row["thread"] == key[3] and row["projectID"] == key[0]
                ),
                None,
            )
            # Window.select would decline this jump. Keep the visible page and bookmark.
            if latest and latest != self.w.task and self.w.composing:
                return
        self.saved.pop(self.origin[:2], None)
        self.reset()
        self.sync()
        if latest and latest != self.w.task and self.key() == key:
            self.w.select(key[0], latest)
            return
        self.w.positions.pop(self.w.task, None)

        if key:
            self.restore.schedule(self.w.feed, lambda: self.key() == key and not self.origin)

    def load(self, page, position=None, full=None):
        key = self.key()
        if not key or page < 1 or (self.origin and key != self.origin):
            return
        w, ui, tr = self.w, self.ui, self.ui.tr
        if self.page:
            self.offsets[self.page] = self.scroll.get_vadjustment().get_value()
        if position is None:
            position = self.offsets.get(page, 0)
        self.restore.cancel()
        self.cancel.set()
        token = self.cancel = Event()
        self.origin = key
        self.result = None
        self.older.set_sensitive(False)
        self.newer.set_sensitive(False)
        self.layout.set_visible(True)
        w.feed.set_visible(False)
        if not self.page:
            self.rows.append(ui.label(tr("Loading…", "正在读取…"), "small"))

        def current():
            return not token.is_set() and self.key() == key and self.origin == key

        def finish(result):
            if not current():
                return
            self.newer.set_sensitive(True)
            if not result:
                self.saved.pop(key[:2], None)
                self.page = 0
                ui.clear(self.rows)
                self.rows.append(
                    ui.label(
                        tr("History unavailable. Reopen the conversation.", "无法读取历史，请重新打开会话。"),
                        "small",
                        True,
                    )
                )
                return
            turns, more, _ = result
            if full and not w.busy and any(t["id"] == full and t["partial"] for t in turns):
                w.select(key[0], full, history=True)
                if not current():
                    return
            self.page = page
            self.result = result
            self.older.set_sensitive(more)
            ui.clear(self.rows)

            def open_turn(cid):
                if current():
                    self.load(page, self.scroll.get_vadjustment().get_value(), cid)

            for turn in turns:
                add_turn(w, ui, self.rows, turn, open_turn)

            self.restore.schedule(self.scroll, current, position)

        w.async_call(lambda: local_reading.earlier(w.root, *key[:-1], page, lambda: not token.is_set()), finish)
