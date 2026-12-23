# SPDX-License-Identifier: MPL-2.0
"""Native temporary conversation. This editor never binds a persistent draft."""

import threading
import temporary
import message_menu
from store import Reject


class TemporaryChat:
    def __init__(self, window, ui):
        self.w, self.ui, self.tr = window, ui, ui.tr
        tr, gtk = self.tr, ui.gtk
        self.binding = window.state["modelBinding"]
        self.channel = window.state["temporaryBinding"]
        self.turn = self.saving = self.pending = None
        self.closed = self.composing = self.keep_requested = False
        self.messages = []
        self.page = ui.box(True, 12, margin_top=14, margin_bottom=14)
        head = ui.box(spacing=6)
        head.append(ui.label(tr("Cleared when you leave.", "离开后清除。"), "small", True, hexpand=True))
        self.keep = ui.button(tr("Keep as Saved Chat", "保留为会话"), self.save, "document-save")
        head.append(self.keep)
        head.append(ui.button(tr("End", "结束"), lambda: window.navigate("task")))
        self.page.append(head)
        self.transcript = ui.box(True, 16, margin_bottom=12)
        self.scroll = ui.scroll(self.transcript)
        self.page.append(self.scroll)
        self.notice = ui.label("", "small", True)
        self.page.append(self.notice)
        composer = ui.box(True, 6)
        composer.add_css_class("compose")
        row = ui.box(spacing=6)
        self.input = gtk.TextView(
            wrap_mode=gtk.WrapMode.WORD_CHAR, top_margin=6, left_margin=6, right_margin=6
        )
        self.input.set_input_hints(gtk.InputHints.PRIVATE | gtk.InputHints.NO_SPELLCHECK)
        self.input.set_tooltip_text(tr("Ctrl+Enter to send", "Ctrl+回车发送"))
        self.buf = self.input.get_buffer()
        self.buf.set_enable_undo(False)
        self.buf.connect("changed", self.enable)
        self.input.connect("preedit-changed", self.preedit)
        keys = gtk.EventControllerKey()
        keys.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.input.add_controller(keys)
        row.append(
            gtk.ScrolledWindow(
                child=self.input,
                hexpand=True,
                min_content_height=54,
                max_content_height=145,
                propagate_natural_height=True,
            )
        )
        self.send = ui.button(tr("Send", "发送"), self.submit, "go-up", "primary", True)
        self.stop = ui.button(tr("Stop", "停止"), self.cancel, "media-playback-stop", only=True)
        for item in (self.send, self.stop):
            item.set_valign(gtk.Align.START)
            row.append(item)
        composer.append(row)
        composer.append(ui.label(window.model_name, "small"))
        self.page.append(composer)
        self.enable()

    def contents(self):
        return self.buf.get_text(*self.buf.get_bounds(), False)

    def preedit(self, _, value):
        self.composing = bool(value)
        self.enable()

    def key(self, _event, key, _code, mods):
        gdk = self.ui.gdk
        if key not in (gdk.KEY_Return, gdk.KEY_KP_Enter) or self.composing:
            return False
        if mods & self.ui.gtk.accelerator_get_default_mod_mask() == gdk.ModifierType.CONTROL_MASK:
            self.submit()
            return True
        return False

    def available(self):
        state = self.w.state or {}
        return (
            state.get("temporaryChat") is True
            and not state.get("setup")
            and state.get("temporaryBinding") == self.channel
            and state.get("modelBinding") == self.binding
        )

    def enable(self, *_):
        if self.closed:
            return
        available = self.available()
        if not available:
            self.notice.set_text(
                self.tr(
                    "Service or model changed. Start a new temporary chat.",
                    "服务或模型已变更，请重新打开临时聊天。",
                )
            )
        idle = not (self.turn or self.saving or self.composing)
        self.stop.set_visible(bool(self.turn))
        self.input.set_editable(not (self.turn or self.saving))
        self.send.set_visible(not self.turn)
        self.send.set_sensitive(available and idle and bool(self.contents().strip()))
        self.keep.set_sensitive(
            available
            and not self.composing
            and not self.keep_requested
            and not self.saving
            and bool(self.messages or self.turn)
        )

    def scroll_down(self):
        def bottom():
            if not self.closed:
                pos = self.scroll.get_vadjustment()
                pos.set_value(pos.get_upper())
            return False

        self.ui.glib.timeout_add(60, bottom)

    def submit(self):
        if self.closed or not self.send.get_sensitive() or not self.available() or self.turn:
            return
        tr = self.tr
        prompt = self.contents()
        messages = [*self.messages, dict(role="user", content=prompt)]
        try:
            temporary.validate(messages, True)
        except (Reject, ValueError):
            self.notice.set_text(tr("Message or conversation too long.", "消息或对话过长。"))
            return
        turn = self.turn = temporary.Turn()
        bubble = self.ui.label(prompt, "pill", True, halign=self.ui.gtk.Align.END)
        response = self.ui.label("…", "answer", True, selectable=True)
        prompt_row = message_menu.private(self, bubble, len(self.messages))
        answer_row = message_menu.private(self, response, len(self.messages) + 1)
        prompt_row.get_first_child().set_visible(False)
        answer_row.get_last_child().set_visible(False)
        self.transcript.append(prompt_row)
        self.transcript.append(answer_row)
        self.notice.set_text("")
        self.buf.set_text("")
        self.scroll_down()
        self.enable()
        # Coalesce rapid provider deltas. Never schedule one GTK callback per token.
        pending = []
        lock = threading.Lock()

        def accept(piece):
            with lock:
                if not turn.cancelled.is_set():
                    pending.append(piece)

        def update():
            if self.turn is not turn:
                return False
            with lock:
                delta = "".join(pending)
                pending.clear()
            if delta:
                response.set_text((response.get_text() if response.get_text() != "…" else "") + delta)
                self.scroll_down()
            return True

        self.ui.glib.timeout_add(80, update)

        def finish(answer):
            if self.turn is not turn:
                return
            self.turn = None
            if not answer:
                self.keep_requested = False
                self.remove_pending(prompt, prompt_row, answer_row)
                self.notice.set_text(
                    tr(
                        "No complete reply. Check the model and try again.",
                        "未收到完整回复，请检查模型后重试。",
                    )
                )
            else:
                self.messages = [*messages, dict(role="assistant", content=answer)]
                response.set_text(answer)
                prompt_row.get_first_child().set_visible(True)
                answer_row.get_last_child().set_visible(True)
                self.scroll_down()
                if self.keep_requested:
                    self.keep_requested = False
                    self.save()
            self.enable()
            self.input.grab_focus()

        self.pending = (prompt, prompt_row, answer_row)
        self.w.async_call(lambda: turn.send(self.w.root, self.channel, messages, accept), finish)

    def remove_pending(self, prompt, bubble, response):
        self.transcript.remove(bubble)
        self.transcript.remove(response)
        self.buf.set_text(prompt)
        self.enable()

    def cancel(self):
        turn, self.turn = self.turn, None
        if turn:
            self.keep_requested = False
            turn.cancel()
            self.remove_pending(*self.pending)
            self.notice.set_text(self.tr("Stopped", "已停止"))
            self.input.grab_focus()

    def save(self):
        if self.closed or self.saving or self.composing or not self.available():
            return
        if self.turn:
            self.keep_requested = True
            self.enable()
            return
        if not self.messages:
            return
        draft = self.contents()
        operation = self.saving = temporary.Promotion()
        messages = self.messages
        self.enable()

        def finish(cid):
            if self.saving is not operation:
                return
            self.saving = None
            if not cid:
                self.notice.set_text(
                    self.tr("Could not save. Your chat is still here.", "未能保存，临时聊天仍在这里。")
                )
                self.enable()
                return
            self.discard()
            self.w.select(None, cid)

        self.w.async_call(lambda: operation.keep(self.w.root, self.binding, messages, draft), finish)

    def discard(self):
        self.closed = True
        if self.saving:
            self.saving.discard()
        if self.turn:
            self.turn.cancel()
        self.turn = self.saving = self.pending = None
        self.messages = []
        self.buf.set_text("")
        self.ui.clear(self.transcript)
        self.w.temp = None
        self.w.pages.remove(self.page)
