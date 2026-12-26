# SPDX-License-Identifier: MPL-2.0
"""GTK client for the bundled, silent Swift timer. No task or model transport."""

import os
import select
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from store import check, decode, encode, uid, verify_root

BUNDLE = Path(__file__).resolve().parents[1]
READY = {"v": 1, "op": "timekeeping", "event": "ready"}


class Channel:
    """Used by a single worker. Only a fresh read may establish a new lease."""

    argument = "--timekeeping"
    greeting = READY
    cancel_event = None
    request_limit = 4096
    reply_limit = 512 * 1024

    def __init__(self, root, identity):
        self.root = Path(root).absolute()
        self.identity = identity
        self.proc = None

    def verify(self):
        check(verify_root(self.root, True) == self.identity)

    def open(self):
        self.verify()
        fd = os.open(self.root, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
        try:
            st = os.fstat(fd)
            check((st.st_dev, st.st_ino) == self.identity)
            self.proc = subprocess.Popen(
                [sys.executable, "-IB", str(BUNDLE / "Device/child.py"), str(os.getpid()),
                 str(BUNDLE / "FloeCoreHost"), self.argument],
                cwd=f"/proc/self/fd/{fd}", pass_fds=(fd,), stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True,
                env={"LANG": "C.UTF-8", "PATH": "/usr/bin:/bin", "HOME": "/nonexistent"},
                umask=0o077,
            )
        finally:
            os.close(fd)
        os.set_blocking(self.proc.stdin.fileno(), False)
        ready = self.receive()
        check(type(ready.get("v")) is int and ready == self.greeting)

    def wait(self, reading, deadline):
        stream = self.proc.stdout if reading else self.proc.stdin
        cancel = self.cancel_event
        while True:
            left = deadline - time.monotonic()
            check(left > 0 and not (cancel and cancel.is_set()))
            timeout = min(left, 0.1) if cancel else left
            readable, writable, _ = select.select([stream] if reading else [], [] if reading else [stream], [], timeout)
            if readable or writable:
                check(not (cancel and cancel.is_set()))
                return

    def receive(self):
        deadline = time.monotonic() + 5
        data = bytearray()
        stream = self.proc.stdout
        while True:
            self.wait(True, deadline)
            chunk = os.read(stream.fileno(), 32768)
            check(chunk and len(data) + len(chunk) <= self.reply_limit)
            data.extend(chunk)
            if b"\n" in chunk:
                check(data.index(10) == len(data) - 1)
                self.verify()
                return decode(data[:-1])

    def exchange(self, action):
        self.verify()
        raw = encode(action) + b"\n"
        check(len(raw) <= self.request_limit and not select.select([self.proc.stdout], [], [], 0)[0])
        # Large frames may exceed the nonblocking pipe's capacity. Never resend a prefix.
        pending = memoryview(raw)
        deadline = time.monotonic() + 5
        while pending:
            self.wait(False, deadline)
            try:
                sent = os.write(self.proc.stdin.fileno(), pending)
            except BlockingIOError:
                continue
            check(sent > 0)
            pending = pending[sent:]
        return self.receive()

    def request(self, action):
        try:
            if self.proc is None:
                check(action == {"op": "read"})
                self.open()
            reply = self.exchange(action)
            if "error" in reply:
                code = reply["error"]
                check(code in ("invalid", "limit", "stale", "busy", "corrupt", "storage"))
                if code not in ("invalid", "limit") or action["op"] == "read":
                    self.close()
                return {"error": code}
            archive = reply["archive"]
            revision = archive["revision"]
            check(type(revision) is int and 0 <= revision < 2**64)
            timers = archive["timers"]
            check(type(timers) is list and type(archive["stopwatch"]["laps"]) is list)
            check(len(timers) == len(reply["remainingText"]) == len(reply["remaining"]))
            check(len(archive["stopwatch"]["laps"]) == len(reply["lapText"]))
            check(type(archive["clockReview"]) is bool)
            check(len({uid(t["id"]) for t in timers}) == len(timers))
            for item in timers:
                check(item["phase"] in ("running", "paused", "finished"))
                check(not item.get("reminder") and item.get("pendingAlarmAction") is None)
                check(isinstance(item["label"], str))
            for key in ("remainingText", "lapText"):
                check(type(reply[key]) is list and all(isinstance(text, str) for text in reply[key]))
            check(isinstance(reply["elapsedText"], str))
            if action["op"] == "csv":
                check(revision == action["revision"] and isinstance(reply["csv"], str))
            return reply
        except Exception:
            self.close()
            return {"error": "storage"}

    def close(self):
        proc, self.proc = self.proc, None
        if proc:
            with proc:
                proc.stdin.close()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()


def available(root, channel=Channel):
    """Handshake only. A probe must never open the archive or send user data."""
    try:
        pipe = channel(root, verify_root(root, True))
        try:
            pipe.open()
            return pipe.identity
        finally:
            pipe.close()
    except Exception:
        return None


class TimerPage:
    def __init__(self, toolbox, page, identity):
        self.tool = toolbox
        self.ui = ui = toolbox.ui
        self.page = page
        self.pipe = Channel(toolbox.window.root, identity)
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="timekeeping")
        self.active = self.closed = self.uncertain = False
        self.frame = self.pending = self.tick = self.prompt = self.closing = None
        self.returned = False
        tr, gtk = ui.tr, ui.gtk
        self.status = ui.label("", "small", True, hexpand=True)
        self.retry = ui.button(tr("Retry loading", "重试读取"), lambda: self.send("read"))
        self.retry.set_visible(False)
        self.export = ui.button(tr("Export", "导出记录"), lambda: self.send("csv"), "document-save")
        header = ui.box(spacing=8)
        for widget in (self.status, self.retry, self.export):
            header.append(widget)
        page.append(header)
        page.append(ui.label(tr("Silent timers keep counting after you close the toolbox. No notifications.",
                                "关闭工具箱后仍会计时，不发送通知。"), "small", True))
        self.review = ui.label(tr("The clock changed. Check your timers.", "系统时钟发生变化，请检查计时结果。"), wrap=True)
        self.review.set_visible(False)
        page.append(self.review)
        self.content = ui.box(True, 10)
        page.append(self.content)
        self.content.append(ui.label(tr("Stopwatch", "秒表"), "section"))
        self.elapsed = ui.label("", "calc-result")
        self.content.append(self.elapsed)
        self.buttons = ui.box(spacing=6)
        self.content.append(self.buttons)
        self.laps = ui.box(True, 4)
        self.content.append(self.laps)
        self.content.append(ui.label(tr("Timers", "倒计时"), "section"))
        row = ui.box(spacing=6)
        self.name = gtk.Entry(hexpand=True, placeholder_text=tr("Timer name", "倒计时名称"))
        self.minutes = gtk.SpinButton.new_with_range(1, 1440, 1)
        self.minutes.set_value(5)
        self.minutes.set_numeric(True)
        self.minutes.update_property([gtk.AccessibleProperty.LABEL], [tr("Minutes", "分钟")])
        self.add = ui.button(tr("Add", "添加"), self.create, style="primary")
        for widget in (self.name, self.minutes, ui.label(tr("min", "分钟")), self.add):
            row.append(widget)
        self.name.connect("changed", self.valid_name)
        self.content.append(row)
        self.rows = ui.box(True, 8)
        self.content.append(self.rows)
        self.content.set_visible(False)
        self.export.set_sensitive(False)
        page.connect("map", lambda *_: self.show())
        page.connect("unmap", lambda *_: self.hide())
        toolbox.dialog.connect("close-request", lambda d: self.defer_close(d.close))
        toolbox.dialog.connect("unrealize", self.shutdown)
        if page.get_mapped():
            self.show()

    def valid_name(self, *_):
        self.add.set_sensitive(bool(self.name.get_text().strip()))

    def create(self):
        self.minutes.update()
        label = self.name.get_text().strip()
        if label:
            self.send("add", label=label, duration=self.minutes.get_value_as_int() * 60)

    def show(self):
        self.active = True
        self.returned = bool(self.pending)
        if not self.pending and not self.uncertain:
            self.send("read")

    def hide(self):
        self.active = False
        self.cancel_tick()

    def cancel_tick(self):
        if self.tick:
            self.ui.glib.source_remove(self.tick)
            self.tick = None

    def refresh(self):
        self.tick = None
        if self.active and not self.closed and not self.closing and self.page.get_mapped():
            self.send("read")
        return False

    def send(self, op, **args):
        if self.closed or not self.active or self.pending or self.closing:
            return
        if op != "read":
            if not self.frame:
                return
            args["revision"] = self.frame["archive"]["revision"]
        self.cancel_tick()
        self.pending = op
        self.retry.set_sensitive(False)
        if op != "read" or not self.frame:
            self.content.set_sensitive(False)
            self.export.set_sensitive(False)
            self.status.set_text(self.ui.tr("Loading…", "正在读取…") if op == "read" else "")
        future = self.worker.submit(self.pipe.request, dict(op=op, **args))
        future.add_done_callback(lambda f: self.ui.glib.idle_add(self.done, f))

    def done(self, future):
        if self.closed:
            return False
        op, self.pending = self.pending, None
        frame = future.result() if not future.exception() else {"error": "storage"}
        tr = self.ui.tr
        error = frame.get("error")
        if error:
            self.uncertain |= error == "storage" and op != "read"
            self.status.set_text({
                "stale": tr("Timers changed. Reload to check.", "计时记录已变化，请重新读取。"),
                "busy": tr("Timers are open in another window.", "另一窗口正在使用计时器。"),
                "corrupt": tr("Cannot read timers. The original is intact.", "无法读取计时记录，原文件已保留。"),
                "invalid": tr("Check the timer name and duration." if op == "add" else "Cannot use these timers.",
                              "请检查名称和时长。" if op == "add" else "无法使用这些计时记录。"),
                "limit": tr("Timer or lap limit reached.", "计时或分段数量已达上限。"),
            }.get(error, tr("Save not confirmed. Reload to check.", "未确认保存，请重新读取。") if self.uncertain
                  else tr("Could not read timers.", "无法读取计时记录。")))
            if error not in ("invalid", "limit") or op == "read":
                self.frame = None
                self.content.set_visible(False)
                self.review.set_visible(False)
        else:
            self.uncertain = False
            if op == "add":
                self.name.set_text("")
            if op != "read" or not self.frame:
                self.status.set_text("")
            self.render(frame)
        self.retry.set_visible(not self.frame)
        self.retry.set_sensitive(True)
        self.content.set_sensitive(bool(self.frame))
        self.export.set_sensitive(bool(self.frame))
        if self.closing:
            close, self.closing = self.closing, None
            close()
        elif self.active and self.frame:
            if self.returned:
                self.returned = False
                self.send("read")
            elif op == "csv" and not error:
                self.choose(frame["csv"])
            elif self.running:
                self.tick = self.ui.glib.timeout_add(1000, self.refresh)
        return False

    def render(self, frame):
        ui, tr = self.ui, self.ui.tr
        archive = frame["archive"]
        watch, timers = archive["stopwatch"], archive["timers"]
        running = watch.get("started") is not None
        self.running = running or any(t["phase"] == "running" for t in timers)
        self.content.set_visible(True)
        self.elapsed.set_text(frame["elapsedText"])
        self.review.set_visible(archive["clockReview"])
        if not self.frame or archive != self.frame["archive"]:
            ui.clear(self.buttons)
            ui.clear(self.laps)
            ui.clear(self.rows)

            def action(title, op, **kwargs):
                # A queued signal from a row replaced during recovery must do nothing.
                def invoke():
                    if self.frame and self.frame["archive"] is archive:
                        self.send(op, **kwargs)
                return ui.button(title, invoke)

            self.buttons.append(action(tr("Pause", "暂停"), "pause") if running
                                else action(tr("Start", "开始"), "start"))
            lap = action(tr("Lap", "分段"), "lap")
            lap.set_sensitive(running)
            self.buttons.append(lap)
            self.buttons.append(action(tr("Reset", "重置"), "reset"))
            for text in frame["lapText"]:
                self.laps.append(ui.label(text))
            self.times = []
            for timer in timers:
                row = ui.box(spacing=6)
                title = ui.label(timer["label"], hexpand=True)
                title.set_tooltip_text(timer["label"])
                row.append(title)
                remaining = ui.label("")
                self.times.append(remaining)
                row.append(remaining)
                phase, key = timer["phase"], timer["id"]
                if phase == "finished":
                    row.append(ui.label(tr("Finished", "已结束"), "small"))
                elif phase == "running":
                    row.append(action(tr("Pause", "暂停"), "pauseTimer", id=key))
                else:
                    row.append(action(tr("Resume", "继续"), "resumeTimer", id=key))
                row.append(action(tr("Delete", "删除"), "remove", id=key))
                self.rows.append(row)
        else:
            frame["archive"] = self.frame["archive"]
        self.frame = frame
        for label, value in zip(self.times, frame["remainingText"]):
            label.set_text(value)
        self.valid_name()

    def choose(self, csv):
        from creative_store import publish_new

        ui, tr = self.ui, self.ui.tr
        panel = ui.box(True, 8)
        chooser = ui.gtk.FileChooserWidget(action=ui.gtk.FileChooserAction.SAVE, vexpand=True)
        chooser.set_current_name("Floe-Timers.csv")
        panel.append(chooser)
        hint = ui.label("", wrap=True)
        panel.append(hint)

        def save():
            if self.closed or not dialog.get_visible():
                return
            target = chooser.get_file()
            path = target.get_path() if target and target.is_native() else None
            if not path or Path(path).suffix.lower() != ".csv":
                hint.set_text(tr("Choose a local .csv file.", "请选择本地 .csv 文件。"))
                return
            try:
                self.pipe.verify()
                publish_new(Path(path), csv.encode("utf-8"))
            except FileExistsError:
                hint.set_text(tr("Choose a new filename.", "文件已存在，请换一个文件名。"))
                return
            except Exception:
                hint.set_text(tr("Could not export.", "导出失败。"))
                return
            dialog.close()
            self.status.set_text(tr("Saved", "已保存"))

        panel.append(ui.margins(ui.button(tr("Save", "保存"), save, style="primary"), 10))
        dialog, _ = self.tool.window.modal(tr("Export", "导出记录"), self.tool.dialog,
                                           panel=panel, width=700, height=490)
        dialog.connect("unrealize", lambda *_: self.show() if self.page.get_mapped() else None)

    def defer_close(self, close):
        if self.closed:
            return False
        if self.closing or self.prompt:
            return True
        self.cancel_tick()
        if self.pending:
            self.closing = close
        elif self.uncertain:
            ui, tr = self.ui, self.ui.tr
            prompt, body = self.tool.window.modal(
                tr("Timer changes", "计时更改"), self.tool.dialog, height=240, width=450
            )
            self.prompt = prompt
            body.append(ui.label(tr("Saving was not confirmed. Reload first or close without checking?",
                                    "无法确认计时更改是否保存。重新读取，还是直接关闭？"), wrap=True))
            prompt.connect("unrealize", lambda *_: setattr(self, "prompt", None))

            def reload():
                prompt.close()
                self.tool.selector.set_selected(len(self.tool.panels) - 1)
                self.ui.glib.idle_add(self.refresh)

            def leave():
                if self.prompt is prompt:
                    self.uncertain = False
                    prompt.close()
                    close()

            retry = ui.button(tr("Retry loading", "重试读取"), reload, style="primary")
            body.append(retry)
            body.append(ui.button(tr("Close anyway", "仍然关闭"), leave))
            retry.grab_focus()
        elif self.pipe.proc is None:
            return False
        else:
            self.closing = close
            self.worker.submit(self.pipe.close).add_done_callback(
                lambda _: self.ui.glib.idle_add(self.finish_close, close)
            )
        return True

    def finish_close(self, close):
        if not self.closed:
            self.shutdown()
            close()
        return False

    def shutdown(self, *_):
        if not self.closed:
            self.closed = True
            self.hide()
            self.worker.submit(self.pipe.close)
            self.worker.shutdown(wait=False)
